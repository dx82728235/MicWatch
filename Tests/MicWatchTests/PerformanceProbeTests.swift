import XCTest
import SwiftUI
import Combine
import JavaScriptCore
@testable import MicWatch

/// Tools/benchmark.py runs the same fixture with isolated storage in both builds.
final class PerformanceProbeTests: XCTestCase {
    func testDetectorMutationBurst() throws {
        guard ProcessInfo.processInfo.environment["MICWATCH_BENCHMARK"] != nil else { return }
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript(#"""
        var __messages=[], __timers=[], __microtasks=[], __textReads=0;
        var window=this;
        window.webkit={messageHandlers:{micwatch:{postMessage:function(m){__messages.push(m);}}}};
        function FakeElement(text){this.nodeType=1;this._text=text||'';this.children=[];this.parentElement=null;this.isSeat=false;}
        Object.defineProperty(FakeElement.prototype,'textContent',{get:function(){__textReads++;return this._text+this.children.map(function(c){return c.textContent;}).join('');}});
        FakeElement.prototype.appendChild=function(child){child.parentElement=this;this.children.push(child);return child;};
        FakeElement.prototype.contains=function(child){return this.children.some(function(c){return c===child||c.contains(child);});};
        FakeElement.prototype.matches=function(selector){return selector==='[data-e2e="mic_seat"]'&&this.isSeat;};
        FakeElement.prototype.closest=function(selector){for(var n=this;n;n=n.parentElement){if(n.matches(selector))return n;}return null;};
        FakeElement.prototype.querySelector=function(selector){for(var i=0;i<this.children.length;i++){if(this.children[i].matches(selector)||this.children[i].querySelector(selector))return this.children[i];}return null;};
        FakeElement.prototype.querySelectorAll=function(){return [];};
        var document={body:new FakeElement(''),documentElement:new FakeElement(''),visibilityState:'hidden',hidden:true,title:'bench',
          addEventListener:function(){},querySelectorAll:function(){return [];}};
        for(var noise=0;noise<600;noise++)document.body.appendChild(new FakeElement('unrelated element '+noise));
        var container=new FakeElement(''), rows=[];
        for(var rowIndex=0;rowIndex<8;rowIndex++){var row=new FakeElement('珑·说话人'+rowIndex+'：初始文本');rows.push(row);container.appendChild(row);}
        document.body.appendChild(container);
        var location={href:'https://douyin.com/fixture'};
        var performance={now:function(){return 0;},getEntriesByType:function(){return [];}};
        function MutationObserver(callback){this.callback=callback;window.__mwObserver=this;}
        MutationObserver.prototype.observe=function(){};
        function queueMicrotask(callback){__microtasks.push(callback);}
        function setTimeout(callback){__timers.push(callback);return __timers.length;}
        function flushTimers(){while(__microtasks.length){__microtasks.shift()();}while(__timers.length){__timers.shift()();}}
        function setInterval(){return 1;} function Blob(){} function Worker(){this.onmessage=null;}
        var URL={createObjectURL:function(){return 'blob:bench';}};
        """#)
        context.evaluateScript(DetectorScript.source)
        XCTAssertNil(context.exception, context.exception?.toString() ?? "")
        context.evaluateScript(#"""
        function runMutationBurst(){
          __textReads=0;
          for(var i=0;i<50;i++){
            rows[7]._text='珑·说话人7：修订'+i;
            __mwObserver.callback([{type:'characterData',target:rows[7],addedNodes:[],removedNodes:[]}]);
          }
          flushTimers();
          return __textReads;
        }
        """#)
        XCTAssertNil(context.exception, context.exception?.toString() ?? "")

        for _ in 0..<8 { _ = context.evaluateScript("runMutationBurst()") }
        var samples = [UInt64]()
        var textReads = [Int]()
        for _ in 0..<40 {
            let start = DispatchTime.now().uptimeNanoseconds
            let result = context.evaluateScript("runMutationBurst()")
            samples.append(DispatchTime.now().uptimeNanoseconds - start)
            textReads.append(Int(result?.toInt32() ?? 0))
        }
        samples.sort()
        let sortedReads = textReads.sorted()
        print("BENCH detector_burst callbacks=50 nodes=600 p50_ns=\(samples[samples.count / 2]) p95_ns=\(samples[samples.count * 95 / 100]) text_reads_p50=\(sortedReads[sortedReads.count / 2])")
        XCTAssertGreaterThan(sortedReads[sortedReads.count / 2], 0)
    }

    @MainActor func testReplay() throws {
        guard let directory = ProcessInfo.processInfo.environment["MICWATCH_BENCHMARK"] else { return }
        let state = AppState(configStore: ConfigStore(fileURL: URL(fileURLWithPath: directory).appendingPathComponent("config.json")))
        XCTAssertTrue(state.addRoom(roomId: "123456", title: "回放"))
        for i in 0..<4 { XCTAssertTrue(state.addTarget(nickname: "关注\(i)")) }
        let seats = (0..<9).map { i in
            SeatSnapshot(nickname: i < 5 ? "嘉宾\(i)" : "关注\(i - 5)", avatarHash: "h\(i)", avatarURL: "", index: i, isMasked: false)
        }
        let snapshots = (0..<50).map { step -> SubtitleSnapshot in
            let lines = (0..<4).map { i in
                SubtitleLine(id: i + 1, nickname: "嘉宾\(i)", body: "今天的歌单更新了\(i == 3 ? step : 0)", isLatest: i == 3)
            }
            return SubtitleSnapshot(lines: lines)
        }
        state.handle(.seats(seats))
        state.handle(.subtitles(snapshots[0]))
        var changes = 0
        let observation = state.objectWillChange.sink { changes += 1 }
        defer { observation.cancel() }
        func measure(_ name: String, count: Int = 1000, run: (Int) -> Void) -> (UInt64, UInt64) {
            for i in 0..<50 { run(i) }
            changes = 0
            var timings = [UInt64]()
            timings.reserveCapacity(count)
            for i in 0..<count {
                let start = DispatchTime.now().uptimeNanoseconds
                run(i)
                timings.append(DispatchTime.now().uptimeNanoseconds - start)
            }
            timings.sort()
            print("BENCH \(name) count=\(count) p50_ns=\(timings[count/2]) p95_ns=\(timings[count*95/100]) total_ns=\(timings.reduce(0,+)) publishes=\(changes)")
            return (timings[count/2], timings[count*95/100])
        }
        let repeatTime = measure("repeat") { _ in state.handle(.subtitles(snapshots[0])) }
        let revisionTime = measure("revision") { i in state.handle(.subtitles(snapshots[i % 50])) }
        let mixedTime = measure("mixed") { i in
            switch i % 10 {
            case 0: state.handle(.seats(seats))
            case 1: state.toggleCollapsed(.events)
            case 2...6: state.handle(.subtitles(snapshots[i % 50]))
            default: state.handle(.subtitles(snapshots[i / 10 * 10 % 50 + 6]))
            }
        }
        let toggleTime = measure("toggle") { _ in state.toggleCollapsed(.targets) }
        let panel = NSHostingView(rootView: MenuPanelView().environmentObject(state))
        panel.frame = CGRect(x: 0, y: 0, width: Theme.panelWidth, height: 720)
        let layoutTime = measure("layout", count: 100) { i in
            state.handle(.subtitles(snapshots[i % 50]))
            panel.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(panel.fittingSize.height, 0)
        }
        XCTAssertEqual(state.seats.count, 9)
        XCTAssertEqual(state.subtitleFeed.count, 4)
        XCTAssertTrue(state.subtitleFeed.contains { $0.body == "今天的歌单更新了49" })
        XCTAssertTrue(state.events.isEmpty)
        print("BENCH_SUMMARY repeat_p50=\(repeatTime.0) revision_p50=\(revisionTime.0) mixed_p50=\(mixedTime.0) toggle_p50=\(toggleTime.0) layout_p50=\(layoutTime.0)")
    }
}
