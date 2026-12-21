import Foundation
import WebKit

/// 注入到隐藏 WKWebView 里的检测脚本。
///
/// ## 设计要点（全部来自真实房间实测，不是推测）
///
/// ### 1. 字幕要读「容器里的完整行」，不能读增量
///
/// 抖音 ASR 的字幕行为实测如下：
/// - 同一句话在 DOM 里是一个独立行，行内两个子节点：`昵称:` 与 `内容`
/// - 该行的内容**逐字追加**："的人来如梦" → "的人来如梦。" → ……
/// - 一句说完后，ASR 会做一次**修订**：整句被替换成带标点的最终版
///   （实测 "淡紫色的回忆太在心里…" → "淡紫色的回忆带在心里，你不会成为我的过去。"，
///    修订版**不是**旧版的前缀）
/// - 容器里同时保留多行，最后一行是正在增长的，前面几行是已完成的最终版
///
/// 所以「addedNodes 增量 + 前缀收敛」这套做法有两个致命问题：
/// - 拿到的永远是半截文本，与直播间显示的完整句不一致
/// - 修订版因为不是前缀，会被误判成新发言，产生大量假发言
///
/// 正确做法：定位到字幕容器，读它当前的子节点集合 —— 那就是直播间的完整显示内容。
///
/// ### 2. 容器定位不依赖 class
///
/// 字幕行与容器的 class 都是构建期哈希（实测 `GO_231FP` / `z9SPI5C4`），随时可能变。
/// 因此定位策略是：找出所有「文本匹配『昵称：内容』」的元素，
/// 取其中**最深的一批**（不含其他匹配元素）为「行」，
/// 再按父节点分组，**取成员最多的那个父节点**作为字幕容器。
/// 实测该策略在 6 次连续采样中稳定命中同一容器。
///
/// ### 3. 隐藏窗口的 WebKit 行为
///
/// - `requestAnimationFrame` **不触发**（隐藏窗口没有合成器）→ 不用它
/// - `setInterval` 被节流到约 0.5/s → 只做兜底心跳
/// - `MutationObserver` **完全可靠** → 检测全部靠它
/// - 状态初始化必须放在 `DOMContentLoaded` 回调内：
///   隐藏窗口首帧的 `setInterval` 可能不可靠，曾导致整个注入脚本静默中断
enum DetectorScript {
    /// 脚本名，WKScriptMessageHandler 的注册名必须与之一致。
    static let messageHandlerName = "micwatch"

    /// 注入时刻：文档开始时，早于页面自身脚本。
    static let injectionTime: WKUserScriptInjectionTime = .atDocumentStart

    static let source: String = """
    (function () {
      if (window.__mwInstalled) { return; }
      window.__mwInstalled = true;

      var NICK_RE = /^([^:：\\n]{1,32})[:：]\\s*(\\S.*)$/;
      var state = {
        seq: 0,
        beatCount: 0,
        workerBeatCount: 0,
        subtitleCount: 0,
        seatCount: 0,
        lastSeatSig: '',
        lastSubFound: 0,
        lastSubRows: 0,
        lastSeatCount: 0,
        ready: false,
        muted: false,
        mutedMediaCount: 0,
        errors: []
      };
      window.__mwState = state;

      // ── 上游消息通道探针 ──────────────────────────────────────────
      //
      // 抖音网页端的消息通道是 HTTP 轮询（`webcast/im/fetch/`），
      // 字幕、麦位、礼物全走这一条通道。
      //
      // 实测「页面活着但字幕停更」的根因就是这条通道被挂死：
      // 页面**连请求都不发了**，但它自身的定时器还正常跑着 ——
      // 所以心跳看门狗永远看不到这个问题。
      //
      // 观测方式用 Resource Timing（只读），**不包装 fetch / XHR**：
      // 包装等于改动页面运行时行为，页面自己的逻辑可能因此出偏差。
      // 代价是「已发出、还没返回」的长轮询在条目里看不到 ——
      // 但那恰好就是我们要检测的状态。
      var perfEpochBase = Date.now() - performance.now();

      function upstreamStats() {
        var s = { reqCount: 0, okCount: 0, failCount: 0, lastOkAt: 0, lastReqAt: 0, latencyMs: 0 };
        try {
          var entries = performance.getEntriesByType('resource');
          for (var i = 0; i < entries.length; i++) {
            var e = entries[i];
            if (!e.name || e.name.indexOf('im/fetch') === -1) { continue; }
            s.reqCount++;
            if (e.startTime > s.lastReqAt) { s.lastReqAt = e.startTime; }
            if (e.responseEnd > 0) {
              s.okCount++;
              if (e.responseEnd > s.lastOkAt) {
                s.lastOkAt = e.responseEnd;
                s.latencyMs = Math.round(e.responseEnd - e.startTime);
              }
            } else {
              s.failCount++;
            }
          }
        } catch (err) { state.errors.push('perf:' + String(err)); }
        // Resource Timing 的时间轴以「导航开始」为原点，要换算回纪元时间
        if (s.lastOkAt > 0) { s.lastOkAt = perfEpochBase + s.lastOkAt; }
        if (s.lastReqAt > 0) { s.lastReqAt = perfEpochBase + s.lastReqAt; }
        return s;
      }

      // ── 页面健康快照 ──────────────────────────────────────────────
      //
      // 页面侧能观测到的「还活着吗」的证据，全部打包进心跳里上报。
      // 判定逻辑放在原生侧（StallDetector），页面只负责采集事实。
      function healthSnapshot() {
        var up = upstreamStats();
        var h = {
          vis: '',
          hid: 0,
          seats: state.lastSeatCount,
          hasSub: state.lastSubFound,
          subRows: state.lastSubRows,
          mCount: 0,
          mPaused: 1,
          mEnded: 0,
          mCt: -1,
          mReady: -1,
          upAge: -1,
          upOk: up.okCount,
          upFail: up.failCount,
          upReq: up.reqCount,
          upLat: up.latencyMs,
          beats: state.beatCount,
          wBeats: state.workerBeatCount,
          href: ''
        };
        try {
          h.vis = document.visibilityState || '';
          h.hid = document.hidden ? 1 : 0;
          h.href = location.href;
        } catch (e) {}
        try {
          var medias = document.querySelectorAll('video, audio');
          h.mCount = medias.length;
          for (var i = 0; i < medias.length; i++) {
            var m = medias[i];
            if (!m.paused) {
              h.mPaused = 0;
              h.mCt = m.currentTime;
              h.mReady = m.readyState;
              h.mEnded = m.ended ? 1 : 0;
              break;
            }
          }
          // 全部处于暂停态时，取第一个看它的详细状态
          if (h.mCount > 0 && h.mPaused === 1) {
            try {
              var m0 = medias[0];
              h.mCt = m0.currentTime;
              h.mReady = m0.readyState;
              h.mEnded = m0.ended ? 1 : 0;
            } catch (e) {}
          }
        } catch (e) {}
        if (up.lastOkAt) {
          h.upAge = Math.round((Date.now() - up.lastOkAt) / 1000);
        }
        return h;
      }

      // ── 音频静音 ──────────────────────────────────────────────
      // 隐藏的 WKWebView 依然会**外放直播间的音频**（实测 video.muted=false,
      // volume=0.6, paused=false）。麦克风检测完全依赖字幕，不依赖本地音频，
      // 所以把媒体元素静音不影响任何检测能力。
      //
      // 实测：video.muted=true 后 currentTime 仍正常推进（36.7 → 40.1），
      // 说明只是静音输出，没有中断播放流。
      function muteAllMedia() {
        var medias = document.querySelectorAll('video, audio');
        var n = 0;
        for (var i = 0; i < medias.length; i++) {
          try {
            medias[i].muted = true;
            medias[i].volume = 0;
            n++;
          } catch (e) {}
        }
        state.mutedMediaCount = n;
        return n;
      }

      // 抖音在重连时会新建 <video>，必须对新元素重新静音。
      function installMediaGuard() {
        if (window.__mwMediaGuard) { return; }
        window.__mwMediaGuard = true;
        var apply = function () { if (state.muted) { muteAllMedia(); } };
        try {
          var mo = new MutationObserver(apply);
          mo.observe(document.documentElement, { childList: true, subtree: true });
        } catch (e) {}
        // 兜底：页面自身可能改写 muted 属性，定时复位
        setInterval(apply, 2000);
      }

      window.__mwSetMuted = function (on) {
        state.muted = !!on;
        installMediaGuard();
        if (state.muted) {
          muteAllMedia();
        } else {
          // 取消静音：恢复抖音自己的音量设置
          var medias = document.querySelectorAll('video, audio');
          for (var i = 0; i < medias.length; i++) {
            try {
              medias[i].muted = false;
              medias[i].volume = 0.6;
            } catch (e) {}
          }
          state.mutedMediaCount = 0;
        }
        return state.mutedMediaCount;
      };

      function send(type, payload) {
        try {
          var msg = { type: type, t: Date.now() };
          if (payload) {
            for (var k in payload) {
              if (Object.prototype.hasOwnProperty.call(payload, k)) { msg[k] = payload[k]; }
            }
          }
          window.webkit.messageHandlers.\(messageHandlerName).postMessage(msg);
        } catch (e) {
          state.errors.push('send:' + String(e));
        }
      }

      function parseLine(text) {
        var s = (text || '').trim();
        if (!s || s.length > 300) { return null; }
        var m = s.match(NICK_RE);
        if (!m) { return null; }
        var nick = m[1].trim();
        var body = m[2].trim();
        if (!nick || nick.length > 24) { return null; }
        if (!body) { return null; }
        if (/[。！？，、.!?]/.test(nick)) { return null; }
        if (/^[0-9]+$/.test(nick)) { return null; }
        // 抖音 ASR 引擎会把内部数据泄漏到字幕容器 DOM 里，实测出现过
        // $RC("B:2","S:2") 与 self.__pace_f.push([1,"14:T1648,"]) 这类文本，
        // 它们同样符合「昵称：内容」形态。真实昵称不含这些编程符号，据此排除。
        if (/["$(){}\\[\\]<>=|;`~,.，。！？、]/.test(nick)) { return null; }
        return { nick: nick, body: body };
      }

      function findSubtitleContainer() {
        var matched = [];
        var walk = function (node) {
          if (node.nodeType !== 1) { return; }
          var hasMatchedDescendant = false;
          for (var i = 0; i < node.children.length; i++) {
            if (walk(node.children[i])) { hasMatchedDescendant = true; }
          }
          // 只保留每个分支中最深的完整字幕行，避免先收集所有祖先再做 O(n²) contains 比较。
          if (hasMatchedDescendant) { return true; }
          if (parseLine(node.textContent)) {
            matched.push(node);
            return true;
          }
          return false;
        };
        walk(document.body);
        if (!matched.length) { return null; }

        // 后序遍历只把没有匹配后代的节点加入 matched，因此这里无需再做两两祖先比较。
        var rows = matched;
        if (!rows.length) { return null; }

        // 按父节点分组，取成员最多的那个父节点 = 字幕容器
        var groups = new Map();
        for (var i = 0; i < rows.length; i++) {
          var p = rows[i].parentElement;
          if (!p) { continue; }
          if (!groups.has(p)) { groups.set(p, []); }
          groups.get(p).push(rows[i]);
        }
        var best = null, bestCount = 0;
        groups.forEach(function (list, p) {
          if (list.length > bestCount) { bestCount = list.length; best = p; }
        });
        // 至少要有 2 行才算容器，避免把单个字幕行误当容器
        return bestCount >= 2 ? best : null;
      }

      var lastLineKeys = [];
      // 给字幕行分配稳定 ID。
      // 行的身份必须稳定：同一句话在增长时正文会变、ASR 修订时正文会整个替换，
      // 用内容做身份都不成立。用 DOM 节点的 WeakMap 身份才是可靠的。
      var rowIds = new WeakMap();
      var nextRowId = 1;

      function publishEmptySubtitles() {
        state.lastSubRows = 0;
        if (!lastLineKeys.length) { return; }
        lastLineKeys = [];
        state.subtitleCount++;
        state.seq++;
        send('subtitles', {
          lines: [],
          count: 0,
          seq: state.seq
        });
      }

      function readSubtitles() {
        var container = findSubtitleContainer();
        // 字幕容器是「抖音自己还在渲染字幕」的直接证据。
        // 容器消失 = 字幕管道断了（要么没人说话，要么抖音把字幕组件卸了），
        // 由原生侧结合其它信号判断。
        state.lastSubFound = container ? 1 : 0;
        if (!container) {
          publishEmptySubtitles();
          return;
        }

        var lines = [];
        for (var i = 0; i < container.children.length; i++) {
          var el = container.children[i];
          var parsed = parseLine(el.textContent);
          if (!parsed) { continue; }
          if (!rowIds.has(el)) { rowIds.set(el, nextRowId++); }
          lines.push({
            id: rowIds.get(el),
            nick: parsed.nick,
            body: parsed.body,
            isLatest: false,
            text: (el.textContent || '').trim().slice(0, 300)
          });
        }
        if (!lines.length) {
          publishEmptySubtitles();
          return;
        }

        // 末尾 DOM 节点可能不是字幕行，最新行应从成功解析的行里选择。
        lines[lines.length - 1].isLatest = true;

        state.subtitleCount++;
        state.lastSubRows = lines.length;

        // 上报的 lines 就是直播间当前显示的完整字幕列表。
        // 用 DOM 行 ID 与原生侧上一快照比较，识别新行与 ASR 修订。
        var keys = lines.map(function (l) { return l.id + '\\u0000' + l.nick + '\\u0000' + l.text; });
        var prevKeys = lastLineKeys;
        var unchanged = keys.length === prevKeys.length && keys.every(function (key, i) { return key === prevKeys[i]; });
        if (unchanged) { return; }
        lastLineKeys = keys;
        state.seq++;

        send('subtitles', {
          lines: lines,
          count: lines.length,
          seq: state.seq
        });
      }

      function readSeats(reason) {
        var seats = [];
        var sig = '';
        try {
          var els = document.querySelectorAll('[data-e2e="mic_seat"]');
          for (var i = 0; i < els.length; i++) {
            var el = els[i];
            // 昵称提取：麦位元素里有多个 span，抖音实测结构是
            //   <span class="HdNQBv3O">昵称</span>   ← 昵称
            //   <span class="">**</span>              ← 性别/等级徽章占位
            // 且**只有 1 号麦位的昵称 span 排在第一个**，其余麦位徽章排在前面。
            // 因此不能取第一个 span，要取「文本最长且不是纯星号」的那个。
            var nick = '';
            try {
              var spans = el.querySelectorAll('span');
              for (var si = 0; si < spans.length; si++) {
                var st = (spans[si].textContent || '').trim();
                if (!st) { continue; }
                if (/^\\*+$/.test(st)) { continue; }
                if (st.length > nick.length) { nick = st; }
              }
            } catch (e) {}
            // 昵称为空 = 平台确实隐藏了该麦位昵称（真实匿名）。
            var masked = !nick;
            var avatarHash = '';
            var avatarUrl = '';
            try {
              // 头像：取第一个 http 源的 img。麦位里还有一个 base64 的徽章图，
              // 用 querySelector('img') 有可能取到它。
              var imgs = el.querySelectorAll('img');
              for (var ii = 0; ii < imgs.length; ii++) {
                var src = imgs[ii].src || '';
                if (src.indexOf('http') !== 0) { continue; }
                avatarUrl = src;
                var tail = src.split('?')[0].split('/').pop() || '';
                var hm = tail.match(/([0-9a-f]{16,})/);
                if (hm) { avatarHash = hm[1]; }
                break;
              }
            } catch (e) {}
            seats.push({
              nick: nick,
              avatarHash: avatarHash,
              avatarUrl: avatarUrl,
              index: i,
              masked: masked
            });
            sig += nick + '|' + avatarHash + '|' + (masked ? 'm' : '') + ';';          }
        } catch (e) {
          state.errors.push('seats:' + String(e));
        }
        state.lastSeatCount = seats.length;
        if (sig !== state.lastSeatSig) {
          state.lastSeatSig = sig;
          state.seatCount = seats.length;
          send('seats', { seats: seats, reason: reason, count: seats.length });
        }
      }

      function attach() {
        if (!document.body) {
          document.addEventListener('DOMContentLoaded', attach);
          return;
        }
        state.ready = true;
        send('ready', { url: location.href, title: document.title });

        // 将一轮 DOM 变化合并为一次微任务扫描，不依赖隐藏 WebView 中可能被节流的计时器。
        var scanScheduled = false;
        var subtitlesDirty = false;
        var seatsDirty = false;
        function nodeTouchesSeat(node) {
          if (!node) { return false; }
          if (node.nodeType === 1) {
            if (node.matches && node.matches('[data-e2e="mic_seat"]')) { return true; }
            if (node.closest && node.closest('[data-e2e="mic_seat"]')) { return true; }
            if (node.querySelector && node.querySelector('[data-e2e="mic_seat"]')) { return true; }
          }
          return node.parentElement && node.parentElement.closest &&
            !!node.parentElement.closest('[data-e2e="mic_seat"]');
        }
        function scheduleDOMScan() {
          if (scanScheduled) { return; }
          scanScheduled = true;
          queueMicrotask(function () {
            scanScheduled = false;
            if (subtitlesDirty) {
              subtitlesDirty = false;
              readSubtitles();
            }
            if (seatsDirty) {
              seatsDirty = false;
              readSeats('mutation');
            }
          });
        }
        var mo = new MutationObserver(function (records) {
          var relevant = false;
          for (var i = 0; i < records.length; i++) {
            var record = records[i];
            if (record.type === 'childList' || record.type === 'characterData') {
              subtitlesDirty = true;
              if (nodeTouchesSeat(record.target)) { seatsDirty = true; }
              relevant = true;
            }
            if (record.type === 'attributes' && record.attributeName === 'data-e2e') {
              subtitlesDirty = true;
              relevant = true;
              if (record.oldValue === 'mic_seat' || nodeTouchesSeat(record.target)) { seatsDirty = true; }
            } else if (record.type === 'attributes' && record.attributeName === 'src' && nodeTouchesSeat(record.target)) {
              seatsDirty = true;
              relevant = true;
            }
            if (record.addedNodes) {
              for (var ai = 0; ai < record.addedNodes.length; ai++) {
                if (nodeTouchesSeat(record.addedNodes[ai])) { seatsDirty = true; relevant = true; }
              }
            }
            if (record.removedNodes) {
              for (var ri = 0; ri < record.removedNodes.length; ri++) {
                if (nodeTouchesSeat(record.removedNodes[ri])) { seatsDirty = true; relevant = true; }
              }
            }
          }
          if (relevant) { scheduleDOMScan(); }
        });
        mo.observe(document.body, {
          childList: true,
          subtree: true,
          characterData: true,
          attributes: true,
          attributeOldValue: true,
          attributeFilter: ['data-e2e', 'src']
        });

        readSeats('init');
        readSubtitles();

        // 兜底心跳：Worker 定时器在隐藏窗口里不被节流，用来判断页面是否还活着
        try {
          var blob = new Blob(
            ['setInterval(function(){ postMessage(1); }, 1000);'],
            { type: 'application/javascript' }
          );
          var worker = new Worker(URL.createObjectURL(blob));
          worker.onmessage = function () {
            state.workerBeatCount++;
            if (state.workerBeatCount % 10 === 0) {
              send('beat', { workerBeats: state.workerBeatCount, seq: state.seq, h: healthSnapshot() });
              // 心跳也顺带重读一次，兜住 observer 漏掉的情况
              readSubtitles();
              readSeats('beat');
            }
          };
        } catch (e) {
          state.errors.push('worker:' + String(e));
        }

        // 主线程定时器：只做兜底，节流到 0.5/s 也无所谓
        setInterval(function () {
          state.beatCount++;
          if (state.beatCount % 5 === 0) {
            send('beat', { beats: state.beatCount, seq: state.seq, h: healthSnapshot() });
          }
        }, 1000);
      }

      attach();
    })();
    """
}
