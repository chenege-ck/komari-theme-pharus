/* Pharus style for Komari v0.10.1 — light + Chinese, no stats bar,
   no header brand, no card left stripe (both removed at the user's request:
   the lighthouse + "tz / 灯塔 · 轻量服务器监控" header and the amber
   left edge on online cards were ugly). CPU: usage is already a percent,
   shown as a 15-second moving average. Cards are created once and updated
   in place so the page never jumps.
   example: {"usage": 12.5}). Live data proves it: /api/recent values are
   0.001–2.7 (i.e. 0.0–2.7% idle) and /api/records/load has a 47.63 spike
   (47.6%, not 4763%). v0.3.0 wrongly multiplied values < 1.5 by 100 and
   left values > 1.5 as-is, so 0.33 showed as 33%, 2.33 showed as 2.3%,
   and the gauge jumped every 3s. Now usage is used as-is, clamped 0–100,
   and displayed as a 15-second moving average so the number stays steady.
   Layout fix: cards are created once and updated in place. v0.3.0 rebuilt
   the whole grid (grid.innerHTML = "") every 3s, replaying the card
   entrance animation each time — that was the whole-screen jumping.
   Data layer uses only Komari public APIs:
   GET /api/public, GET /api/nodes, GET /api/recent/:uuid,
   GET /api/task/ping, GET /api/records/ping?uuid=…&hours=24.
   Ping chips show the latest latency + 24h loss; clicking "当前延迟"
   opens the full 24h timeline (one chart per task, with avg/min/max/loss).
   The server downsamples long windows (5-min points for 24h, 1-min for 1h),
   and ping tasks only started ~10:50 on 2026-12-04, so the 24h timeline
   only has data from then until a full day has passed.
   Billing extras come from theme_settings: per-node fields
   (hk_/sg_trafficLimitGB, expires, price, bandwidthMbps, resetDay,
   trafficMode, usedGB) win, then nodeSettings JSON, then the node's own
   traffic_limit/expired_at/price. Cycle traffic = manual usedGB if filled,
   else API totals by trafficMode (both/up/down, default both).
   Billing traffic shows as GiB/TiB (e.g. "3.7 GiB / 2.0 TiB"), bandwidth as
   "5000 Mbps". Card header shows region code (HK/SG), "OS · cores"
   (e.g. "Alpine Linux v3.23 · 2C") and masked IPs. IPs come from JSON-RPC
   common:getNodes — NOT REST /api/nodes, which never returns IPs to guests
   even with the switch on. With the panel's "向访客显示部分IP地址" switch
   on, guests get server-masked IPs (8.*.*.* / 2602:*:*:*:*:*:*:*, first
   segment only); with it off, or on REST, the IP lines stay hidden.
   No admin endpoints, no tokens, no external CDN.
   性能趋势：卡片里的 CPU / 内存 / 磁盘 / 网络 / 连接数 / 进程历史曲线，
   时间范围 实时 / 1小时 / 6小时 / 1天（自定义没做，卡片里放不下日期选择器）。
   实时用 /api/recent（3 秒刷新，约 1 分钟窗口）；1 小时以上用
   /api/records/load?hours=N——这是唯一一个返回全量指标的 history 接口
   （cpu / ram / swap / disk / load / net_in / net_out / connections /
   connections_udp / process / temp / gpu 都在一个 record 里，每分钟 1 个点；
   /api/records/cpu、/api/records/mem 等路径不存在，返回的是首页 HTML）。
   注意 /api/recent 和 /api/records/load 的字段形状不同（前者是嵌套对象
   cpu:{usage}、ram:{used,total}、network:{up,down}、connections:{tcp,udp}，
   后者是扁平字段 cpu、ram、net_in、net_out、connections、connections_udp），
   trendValue() 两边都兼容。records 里 ram_total / disk_total 是 0，
   内存/磁盘百分比用节点本身的 mem_total / disk_total 算。
   排版（v0.4.5，按用户 2026-12-06 发的另一款主题截图改）：数字全部用无衬线
   字体（不用等宽了）；内存/Swap/磁盘/周期流量用分段条（20 个小方块，
   内存紫、磁盘橙、Swap 玫红、流量绿）；上下行改成大号彩色速率（上行蓝、
   下行绿）+ 圆点实时迷你图（上行绿点、下行黄点，点越大速率越高）+
   出站/入站累计；价格改成卡片头右上角的绿色小 pill（€11.88/年那种）；
   延迟 chip 改成整行（名字 | 延迟 | 丢包）；TCP/UDP 拆成两行绿字；
   周期流量标签显示“剩余 X · N天后重置”（按重置日算天数）。
   性能趋势默认隐藏（v0.4.6）：点服务器名字或 CPU 大圆圈才展开，再点收起。
   延迟 24 小时圆点（v0.4.7）：每个任务下面常驻一排圆点，每个采样一个点，
   绿 = 通、红 = 超时，点太多时均匀采样到最多 30 个；点任务那行还是展开
   详细的 24 小时曲线。v0.4.10：圆点改成按段聚合——每段一个点，一段里有
   一次超时就红，均匀采样漏掉的大部分超时现在都看得见。v0.4.11：圆点从
   30 个改成 24 个，一点约一小时，按住圆点显示这段的时间范围和超时次数。
   节点信息只剩进程数 / TCP / UDP（v0.4.8）：CPU 型号、内核、架构三项
   用户让隐藏；在线时长改成中文天格式（3天9小时、9小时30分这种）。
   v0.8.0：流媒体与 AI 解锁功能全部删除。*/
(function () {
  "use strict";
  var grid = document.getElementById("grid");
  var emptyEl = document.getElementById("empty");
  var errorEl = document.getElementById("error");
  var connEl = document.getElementById("conn");
  var connText = document.getElementById("conn-text");
  var tpl = document.getElementById("card-tpl");
  var groupBtn = document.getElementById("group-toggle");
  var themeBtn = document.getElementById("theme-btn");
  var siteNameEl = document.getElementById("site-name"); // may be null: header brand removed in v0.3.2

  var nodes = [];
  var latest = {};
  var recent = {};       // uuid -> full /api/recent array (for the live trend window)
  var history = {};      // uuid -> [cpu % (already percent), ...] latest last
  var trendState = {};   // uuid -> { metric: "cpu", range: "live" | 1 | 6 | 24 }
  var trendOpen = {};    // uuid -> 性能趋势是否展开（默认收起，点名字或 CPU 圆圈展开）
  var trendCache = {};   // uuid -> { hours: { records, at } }
  var trendSig = {};     // uuid -> last rendered trend signature
  var pingTasks = [];
  var pingData = {};      // uuid -> { taskId: { name, latency, loss, avg, min, max } }
  var pingSeries = {};    // uuid -> { taskId: { name, points: [{t, v}], avg, min, max, loss } }
  var pingExpanded = {};  // uuid -> timeline open?
  var pingLong = {};      // uuid -> { taskId: series } 展开图用，拉全部保存数据（10天）
  var pingLoaded = false; // true once the first ping fetch has completed
  var pingRetryTimer = null;
  var grouped = false;
  var intervalSec = 3;
  var timer = null, pingTimer = null;
  var nodeSettings = {};
  var cards = {};         // uuid -> card element, created once
  var layoutKey = "";     // node order + grouping; rebuild only when it changes
  var pingSig = {};       // uuid -> last rendered ping signature

  // ---- appearance: default follows system (light on the user's phone) ----
  var appearance = localStorage.getItem("appearance") || "system";
  function applyAppearance() {
    var dark = appearance === "dark" || (appearance === "system" && window.matchMedia("(prefers-color-scheme: dark)").matches);
    document.documentElement.setAttribute("data-theme", dark ? "dark" : "light");
    themeBtn.textContent = appearance === "dark" ? "深色" : appearance === "light" ? "浅色" : "跟随系统";
  }
  themeBtn.addEventListener("click", function () {
    appearance = appearance === "system" ? "dark" : appearance === "dark" ? "light" : "system";
    localStorage.setItem("appearance", appearance);
    applyAppearance();
  });
  applyAppearance();

  groupBtn.addEventListener("click", function () {
    grouped = !grouped;
    groupBtn.setAttribute("aria-pressed", String(grouped));
    groupBtn.textContent = grouped ? "按地区分组" : "平铺";
    render();
  });

  // ---- formatting: memory / disk / traffic always in G (GB, 1024-based) ----
  function fmtGB(n) {
    if (n == null || isNaN(n)) return "—";
    return (n / 1073741824).toFixed(2) + " G";
  }
  function fmtBytes(n) {
    if (n == null || isNaN(n)) return "—";
    var u = ["B", "KiB", "MiB", "GiB", "TiB"];
    var i = 0, v = n;
    while (v >= 1024 && i < u.length - 1) { v /= 1024; i++; }
    if (i === 0) return Math.round(v) + " B";
    return (v >= 100 ? Math.round(v) : v.toFixed(1)) + " " + u[i];
  }
  function fmtSpeed(n) { return n == null ? "—" : fmtBytes(n) + "/s"; }
  function fmtUptime(s) {
    if (s == null) return "—";
    var d = Math.floor(s / 86400), h = Math.floor(s % 86400 / 3600), m = Math.floor(s % 3600 / 60);
    if (d > 0) return d + "天" + (h > 0 ? h + "小时" : "");
    if (h > 0) return h + "小时" + (m > 0 ? m + "分" : "");
    if (m > 0) return m + "分";
    return Math.floor(s) + "秒";
  }
  function fmtDate(s) {
    if (!s) return "—";
    var d = new Date(s);
    return isNaN(d) ? "—" : d.getFullYear() + "-" + String(d.getMonth() + 1).padStart(2, "0") + "-" + String(d.getDate()).padStart(2, "0");
  }
  function esc(s) {
    return String(s == null ? "" : s).replace(/[&<>"']/g, function (c) {
      return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c];
    });
  }
  function pct(used, total) {
    if (!total || total <= 0) return 0;
    return Math.max(0, Math.min(100, used / total * 100));
  }
  // cpu.usage is already a percentage (0–100). Clamp for the gauge only.
  function cpuPct(rec) {
    if (!rec || !rec.cpu) return null;
    var u = rec.cpu.usage != null ? rec.cpu.usage : rec.cpu;
    if (u == null || isNaN(u)) return null;
    return Math.max(0, Math.min(100, u));
  }
  // 15-second moving average (last 5 x 3s samples) — kills the 3s jitter.
  function smoothCpu(uuid) {
    var pts = history[uuid] || [];
    if (!pts.length) return null;
    var n = Math.min(5, pts.length);
    var sum = 0;
    for (var i = pts.length - n; i < pts.length; i++) sum += pts[i];
    return sum / n;
  }
  function parseNodeSettings(v) {
    if (!v) return {};
    if (typeof v === "object") return v;
    try { var o = JSON.parse(v); return o && typeof o === "object" ? o : {}; }
    catch (e) { return {}; }
  }
  // 主题设置里按节点单独填的计费项（总流量 / 价格 / 到期 / 带宽 / 重置日 /
  // 流量统计方式 / 手动已用流量），填了就优先于 JSON 和 Komari 节点本身的设置。
  function normTrafficMode(v) {
    var s = String(v == null ? "" : v).trim().toLowerCase();
    if (s === "up" || s === "上传" || s === "upload") return "up";
    if (s === "down" || s === "下载" || s === "download") return "down";
    return "both";
  }
  function applySimpleBilling(s) {
    var map = { "hk_": "香港", "sg_": "新加坡" };
    Object.keys(map).forEach(function (prefix) {
      var name = map[prefix];
      var cur = nodeSettings[name] || {};
      var limit = Number(s[prefix + "trafficLimitGB"]);
      var bw = Number(s[prefix + "bandwidthMbps"]);
      var rd = Number(s[prefix + "resetDay"]);
      var used = Number(s[prefix + "usedGB"]);
      if (limit > 0) cur.trafficLimitGB = limit;
      if (s[prefix + "expires"]) cur.expires = s[prefix + "expires"];
      if (s[prefix + "price"]) cur.price = s[prefix + "price"];
      if (bw > 0) cur.bandwidthMbps = bw;
      if (rd > 0) cur.resetDay = rd;
      if (s[prefix + "trafficMode"]) cur.trafficMode = normTrafficMode(s[prefix + "trafficMode"]);
      if (used > 0) cur.usedGB = used;
      if (Object.keys(cur).length) nodeSettings[name] = cur;
    });
  }
  // 地区：国旗 emoji 转成 HK / SG 这种代码；已经是代码的直接用。
  var REGION_CODE = { "🇭🇰": "HK", "🇸🇬": "SG", "🇯🇵": "JP", "🇰🇷": "KR", "🇺🇸": "US", "🇨🇳": "CN", "🇹🇼": "TW", "🇬🇧": "GB", "🇩🇪": "DE", "🇳🇱": "NL", "🇫🇷": "FR" };
  var CODE_FLAG = { "HK": "🇭🇰", "SG": "🇸🇬", "JP": "🇯🇵", "KR": "🇰🇷", "US": "🇺🇸", "CN": "🇨🇳", "TW": "🇹🇼", "GB": "🇬🇧", "DE": "🇩🇪", "NL": "🇳🇱", "FR": "🇫🇷" };
  function regionCode(r) {
    if (!r) return "";
    return REGION_CODE[r] || r;
  }
  function regionFlag(r) {
    if (!r) return "";
    if (REGION_CODE[r]) return r;
    return CODE_FLAG[r] || "";
  }
  // 分段条：20 个小方块，填满个数 = 百分比；只在签名变了才重画。
  function segBar(el, pctVal, color) {
    if (!el) return;
    var n = 20;
    var filled = pctVal == null ? 0 : Math.max(0, Math.min(n, Math.round(pctVal / 100 * n)));
    var sig = filled + "|" + color;
    if (el.dataset.segSig === sig) return;
    el.dataset.segSig = sig;
    var html = "";
    for (var i = 0; i < n; i++) html += '<span class="seg"' + (i < filled ? ' style="background:' + color + '"' : "") + '></span>';
    el.innerHTML = html;
  }
  // 到下个重置日还有几天（重置日是每月几号）。
  function daysUntilReset(day) {
    if (!day || day < 1 || day > 31) return null;
    var now = new Date();
    var y = now.getFullYear(), m = now.getMonth();
    var target = new Date(y, m, day);
    if (target.getDate() !== day) target = new Date(y, m + 1, 0);
    if (target <= now) { target = new Date(y, m + 1, day); if (target.getDate() !== day) target = new Date(y, m + 2, 0); }
    return Math.ceil((target - now) / 86400000);
  }
  // IP 只脱敏显示。面板开了“向访客显示部分IP地址”后，RPC common:getNodes
  // 会给访客返回已脱敏的 IP（形如 8.*.*.* / 2602:*:*:*:*:*:*:*，只留第一段），
  // 这种直接原样显示；管理员登录时拿到的是完整 IP，再按前两段脱敏。
  // 注意：REST /api/nodes 对访客永远不返回 IP，开了开关也没用，所以节点
  // 列表必须走 RPC common:getNodes 拿。
  function maskIPv4(ip) {
    var s = String(ip || "");
    if (s.indexOf("*") >= 0) return s;
    var p = s.split(".");
    return p.length === 4 ? p[0] + "." + p[1] + ".***.***" : s;
  }
  function maskIPv6(ip) {
    var s = String(ip || "");
    if (s.indexOf("*") >= 0) return s;
    var p = s.split(":");
    return p.length >= 2 ? p[0] + ":" + p[1] + ":****" : s;
  }

  function setConn(ok, text) {
    connEl.classList.toggle("conn-up", !!ok);
    connEl.classList.toggle("conn-down", !ok);
    connText.textContent = text;
  }

  // ---- fetching ----
  function getJSON(url) {
    return fetch(url, { headers: { Accept: "application/json" } }).then(function (r) {
      if (!r.ok) throw new Error("HTTP " + r.status);
      return r.json();
    }).then(function (j) { return j && j.data !== undefined ? j.data : j; });
  }
  // 节点列表走 JSON-RPC common:getNodes（不是 REST /api/nodes）：
  // 面板开了“向访客显示部分IP地址”后，只有 RPC 会给访客返回脱敏 IP，
  // REST 接口对访客永远清空 IP。RPC 不通时回退到 REST（只是没有 IP）。
  function postRPC(method, params) {
    return fetch("/api/rpc2", {
      method: "POST",
      headers: { "Content-Type": "application/json", Accept: "application/json" },
      body: JSON.stringify({ jsonrpc: "2.0", method: method, params: params || {}, id: 1 })
    }).then(function (r) {
      if (!r.ok) throw new Error("HTTP " + r.status);
      return r.json();
    }).then(function (j) {
      if (j && j.error) throw new Error(j.error.message || "RPC error");
      return j ? j.result : null;
    });
  }
  function fetchNodes() {
    return postRPC("common:getNodes").then(function (map) {
      var list = [];
      if (map) Object.keys(map).forEach(function (k) { list.push(map[k]); });
      return list;
    }).catch(function () { return getJSON("/api/nodes"); });
  }

  function refresh() {
    return fetchNodes().then(function (list) {
      nodes = Array.isArray(list) ? list.filter(function (n) { return !n.hidden; }) : [];
      setConn(true, "实时推送");
      errorEl.hidden = true;
      var jobs = nodes.map(function (n) {
        return getJSON("/api/recent/" + encodeURIComponent(n.uuid)).then(function (arr) {
          if (Array.isArray(arr) && arr.length) {
            recent[n.uuid] = arr;
            latest[n.uuid] = arr[arr.length - 1];
            history[n.uuid] = arr.map(function (e) { var p = cpuPct(e); return p == null ? 0 : p; });
          }
        }).catch(function () { /* node may be offline: keep last known */ });
      });
      return Promise.all(jobs);
    }).then(render).catch(function (e) {
      setConn(false, "连接失败");
      if (!nodes.length) { errorEl.hidden = false; document.getElementById("error-hint").textContent = "拉不到数据（" + e.message + "），稍后会自动重试。"; }
    });
  }

  // Ping: 24-hour window, refreshed every 5 minutes. value -1 = timeout/loss.
  // The response also carries per-task stats (avg/min/max/loss/total) computed
  // by the server over the same window — use those, not a recompute.
  // The first fetch must wait until the node list has loaded: at page init
  // nodes is still [], so fetching here would fetch nothing and the cards
  // would wrongly say "no ping tasks" for up to 5 minutes (until the timer
  // fires). init() therefore calls refreshPing() only after refresh() resolves.
  function schedulePingRetry() {
    if (pingRetryTimer) return;
    pingRetryTimer = setTimeout(function () { pingRetryTimer = null; refreshPing(); }, 10000);
  }

  // 1 分钟细点缓存：面板 hours<=6 给 1 分钟点，hours=24 只给 5 分钟聚合。
  // 把每次拉到的细点存浏览器本地，拼满 24 小时波浪；丢包率仍用面板 24 小时统计。
  function loadPingCache() {
    try { return JSON.parse(localStorage.getItem("pharus-ping-cache") || "{}"); } catch (e) { return {}; }
  }
  function savePingCache(c) {
    try { localStorage.setItem("pharus-ping-cache", JSON.stringify(c)); } catch (e) {}
  }
  function mergeFinePoints(uuid, taskId, points) {
    var cache = loadPingCache();
    var key = uuid + "|" + taskId;
    var map = {};
    (cache[key] || []).forEach(function (pt) { map[pt.t] = pt.v; });
    points.forEach(function (pt) { map[pt.t] = pt.v; });
    var cutoff = Date.now() - 24 * 3600 * 1000;
    var merged = Object.keys(map).map(function (t) { return { t: +t, v: map[t] }; })
      .filter(function (pt) { return pt.t >= cutoff; })
      .sort(function (a, b) { return a.t - b.t; });
    cache[key] = merged;
    savePingCache(cache);
    return merged;
  }
  // hours=24 全量（丢包/平均/时间线）；hours=2 轻量实时刷新，只更新最新延迟和柱子尾部。
  function refreshPing(hours) {
    var light = hours && hours < 24;
    return getJSON("/api/task/ping").then(function (tasks) {
      pingTasks = Array.isArray(tasks) ? tasks : [];
      return Promise.all(nodes.map(function (n) {
        return getJSON("/api/records/ping?uuid=" + encodeURIComponent(n.uuid) + "&hours=" + (hours || 24)).then(function (d) {
          var recs = (d && d.records) || [];
          var stats = {};
          (d && d.tasks || []).forEach(function (t) { stats[t.id] = t; });
          var byTask = {};
          recs.forEach(function (r) {
            var t = byTask[r.task_id] || (byTask[r.task_id] = { total: 0, lost: 0, last: null, lastTime: "", points: [] });
            t.total++;
            if (r.value == null || r.value < 0) t.lost++;
            if (!t.lastTime || r.time >= t.lastTime) { t.lastTime = r.time; t.last = r.value; }
            t.points.push({ t: new Date(r.time).getTime(), v: r.value });
          });
          var out = {}, series = {};
          pingTasks.forEach(function (task) {
            var applies = task.default_on || (task.clients || []).indexOf(n.uuid) !== -1;
            if (!applies || !byTask[task.id]) return;
            var b = byTask[task.id];
            var s = stats[task.id] || {};
            b.points.sort(function (a, b2) { return a.t - b2.t; });
            var loss = s.loss != null ? s.loss : (b.total ? b.lost / b.total * 100 : 0);
            out[task.id] = {
              name: task.name,
              latency: b.last != null && b.last >= 0 ? b.last : null,
              loss: loss,
              avg: s.avg, min: s.min, max: s.max
            };
            series[task.id] = {
              name: task.name, points: b.points,
              avg: s.avg, min: s.min, max: s.max, loss: loss, total: s.total || b.total
            };
          });
          if (light && pingSeries[n.uuid]) {
            Object.keys(series).forEach(function (id) {
              var fine = mergeFinePoints(n.uuid, id, series[id].points);
              var oldS = pingSeries[n.uuid][id];
              if (!oldS) { series[id].points = fine; pingSeries[n.uuid][id] = series[id]; return; }
              var fineStart = fine.length ? fine[0].t : Infinity;
              var kept = oldS.points.filter(function (pt) { return pt.t < fineStart; });
              oldS.points = kept.concat(fine);
              if (pingData[n.uuid] && pingData[n.uuid][id] && out[id]) {
                pingData[n.uuid][id].latency = out[id].latency;
              }
            });
          } else {
            pingData[n.uuid] = out;
            pingSeries[n.uuid] = series;
            getJSON("/api/records/ping?uuid=" + encodeURIComponent(n.uuid) + "&hours=240").then(function (d2) {
              var recs2 = (d2 && d2.records) || [];
              var stats2 = {};
              (d2 && d2.tasks || []).forEach(function (t) { stats2[t.id] = t; });
              var longSeries = {};
              recs2.forEach(function (r) {
                var s2 = longSeries[r.task_id] || (longSeries[r.task_id] = { name: "", points: [] });
                s2.points.push({ t: new Date(r.time).getTime(), v: r.value });
              });
              Object.keys(longSeries).forEach(function (id) {
                var st = stats2[id] || {};
                longSeries[id].name = (series[id] && series[id].name) || "";
                longSeries[id].points.sort(function (a, b) { return a.t - b.t; });
                longSeries[id].avg = st.avg; longSeries[id].min = st.min;
                longSeries[id].max = st.max; longSeries[id].loss = st.loss;
              });
              pingLong[n.uuid] = longSeries;
              render();
            }).catch(function () {});
          }
        }).catch(function () { schedulePingRetry(); /* retry in 10s, don't wait 5 min */ });
      }));
    }).then(function () { pingLoaded = true; render(); }).catch(function () { schedulePingRetry(); /* ping unavailable: retry in 10s */ });
  }

  function fmtClock(ms) {
    var d = new Date(ms);
    return String(d.getHours()).padStart(2, "0") + ":" + String(d.getMinutes()).padStart(2, "0");
  }
  // 带日期的时钟：24 小时跨度里首尾两个点经常是同一个钟点（比如都是 12:10），
  // 只写 HH:MM 会显示成“12:10 – 12:10”，看着像 0 长度——必须带上日期。
  function fmtDayClock(ms) {
    var d = new Date(ms);
    return (d.getMonth() + 1) + "-" + String(d.getDate()).padStart(2, "0") + " " + fmtClock(ms);
  }

  // One task's 24h timeline as an inline SVG: x = last 24h, y = ms, red dots = loss.
  // Big display: 120px tall so the line and the loss dots are easy to read on a phone.
  function pingChartSVG(s) {
    var W = 300, H = 120, PAD = 4;
    var now = Date.now(), start = s.points.length ? s.points[0].t : now - 24 * 3600 * 1000;
    var maxV = 100;
    s.points.forEach(function (p) { if (p.v != null && p.v > 0) maxV = Math.max(maxV, p.v); });
    maxV = Math.ceil(maxV * 1.1 / 50) * 50;
    function x(t) { return PAD + (Math.max(start, Math.min(now, t)) - start) / (now - start) * (W - 2 * PAD); }
    function y(v) { return H - PAD - v / maxV * (H - 2 * PAD); }
    var d = "";
    var first = true;
    s.points.forEach(function (p) {
      if (p.v == null || p.v < 0) { first = true; return; } // loss breaks the line
      d += (first ? "M" : "L") + x(p.t).toFixed(1) + "," + y(p.v).toFixed(1) + " ";
      first = false;
    });
    var dots = s.points.filter(function (p) { return p.v == null || p.v < 0; })
      .map(function (p) { return '<circle cx="' + x(p.t).toFixed(1) + '" cy="' + (PAD + 4) + '" r="3.5" fill="#dc2626"/>'; }).join("");
    var labels = [0, 0.25, 0.5, 0.75, 1].map(function (f) {
      var h = f * 24;
      var t = start + f * (now - start);
      // 第一个标签带上日期（“12-06 12:14”），不然 24 小时跨度里看不出是哪天；
      // 它比别的标签长，所以 6 小时那个往右挪一点，免得撞上。
      var lx = h === 0 ? PAD : h === 6 ? x(t) - 8 : h === 24 ? W - PAD - 20 : x(t) - 14;
      var txt = h === 0 ? fmtDayClock(t) : h === 24 ? "现在" : fmtDayClock(t);
      return '<text x="' + lx.toFixed(0) + '" y="' + (H - 3) + '" font-size="10" fill="currentColor" opacity="0.55">' + txt + '</text>';
    }).join("");
    return '<svg class="ping-chart-svg" viewBox="0 0 ' + W + ' ' + H + '" preserveAspectRatio="none" role="img" aria-label="' + esc(s.name) + ' 24小时延迟走势">' +
      '<line x1="' + PAD + '" y1="' + (H - 16) + '" x2="' + (W - PAD) + '" y2="' + (H - 16) + '" stroke="currentColor" stroke-width="0.5" opacity="0.2"/>' +
      '<path d="' + esc(d) + '" fill="none" stroke="#16a34a" stroke-width="2"/>' + dots + labels + '</svg>';
  }

  // ---- performance trend: metric defs, value extraction, chart, fetching ----
  // /api/recent (nested) and /api/records/load (flat) have different shapes;
  // trendValue handles both. mem/disk totals are 0 in load records, so the
  // node's own mem_total / disk_total is used for the percent.
  var TREND_METRICS = {
    cpu: { name: "CPU", color: "#2563eb", fmt: function (v) { return v == null ? "—" : v.toFixed(2) + "%"; },
      get: function (r) { return r.cpu != null ? (typeof r.cpu === "object" ? r.cpu.usage : r.cpu) : null; } },
    mem: { name: "内存", color: "#9333ea", fmt: function (v) { return v == null ? "—" : v.toFixed(2) + "%"; },
      get: function (r, n) {
        var u = r.ram != null ? (typeof r.ram === "object" ? r.ram.used : r.ram) : null;
        var t = (r.ram && typeof r.ram === "object" && r.ram.total) ? r.ram.total : n.mem_total;
        return u == null || !t ? null : u / t * 100;
      } },
    disk: { name: "磁盘", color: "#7c3aed", fmt: function (v) { return v == null ? "—" : v.toFixed(2) + "%"; },
      get: function (r, n) {
        var u = r.disk != null ? (typeof r.disk === "object" ? r.disk.used : r.disk) : null;
        var t = (r.disk && typeof r.disk === "object" && r.disk.total) ? r.disk.total : n.disk_total;
        return u == null || !t ? null : u / t * 100;
      } },
    net: { name: "网络", color: "#2563eb", fmt: function (v) { return fmtSpeed(v); },
      get: function (r) { return r.network ? (r.network.up || 0) + (r.network.down || 0) : (r.net_in || 0) + (r.net_out || 0); } },
    conn: { name: "连接数", color: "#0891b2", fmt: function (v) { return v == null ? "—" : String(Math.round(v)); },
      get: function (r) { return (r.connections && typeof r.connections === "object") ? (r.connections.tcp || 0) + (r.connections.udp || 0) : (r.connections || 0) + (r.connections_udp || 0); } },
    proc: { name: "进程", color: "#059669", fmt: function (v) { return v == null ? "—" : String(Math.round(v)); },
      get: function (r) { return r.process; } }
  };
  function trendPoints(uuid, node, metric, range) {
    var m = TREND_METRICS[metric] || TREND_METRICS.cpu;
    var raw = [];
    if (range === "live") {
      raw = recent[uuid] || [];
    } else {
      var c = (trendCache[uuid] || {})[range];
      raw = c ? c.records : [];
    }
    var pts = [];
    raw.forEach(function (r) {
      var v = m.get(r, node);
      if (v == null || isNaN(v)) return;
      var t = r.updated_at ? new Date(r.updated_at).getTime() : (r.time ? new Date(r.time).getTime() : 0);
      pts.push({ t: t, v: v });
    });
    pts.sort(function (a, b) { return a.t - b.t; });
    return pts;
  }
  function fetchTrend(uuid, hours) {
    var cache = trendCache[uuid] || (trendCache[uuid] = {});
    cache[hours] = cache[hours] || {};
    if (cache[hours].loading) return;
    cache[hours].loading = true;
    getJSON("/api/records/load?uuid=" + encodeURIComponent(uuid) + "&hours=" + hours).then(function (d) {
      cache[hours] = { records: (d && d.records) || [], at: Date.now() };
      render();
    }).catch(function () {
      cache[hours] = { records: [], at: 0 };
      render();
    });
  }
  // 5-minute refresh for non-live ranges, alongside the ping refresh.
  function refreshTrends() {
    nodes.forEach(function (n) {
      var ts = trendState[n.uuid];
      if (!ts || ts.range === "live") return;
      var c = (trendCache[n.uuid] || {})[ts.range];
      if (!c || !c.at || Date.now() - c.at > 4 * 60 * 1000) fetchTrend(n.uuid, ts.range);
    });
  }
  // Trend chart: area + line, y auto-scaled to the data range (like the detail
  // page — a flat 0.22–0.28% CPU still shows its wiggles), 3 y labels.
  function trendChartSVG(pts, metric) {
    var W = 300, H = 120, PAD = 4;
    var vs = pts.map(function (p) { return p.v; });
    var lo = Math.min.apply(null, vs), hi = Math.max.apply(null, vs);
    if (hi - lo < 1e-9) { lo -= 1; hi += 1; }
    var pad = (hi - lo) * 0.15;
    lo -= pad; hi += pad;
    var t0 = pts[0].t, t1 = pts[pts.length - 1].t;
    if (t1 - t0 < 1) t1 = t0 + 60000;
    function x(t) { return PAD + (t - t0) / (t1 - t0) * (W - 2 * PAD); }
    function y(v) { return H - 18 - (v - lo) / (hi - lo) * (H - 18 - 2 * PAD); }
    var line = "", first = true;
    pts.forEach(function (p) {
      line += (first ? "M" : "L") + x(p.t).toFixed(1) + "," + y(p.v).toFixed(1) + " ";
      first = false;
    });
    var area = line + "L" + x(t1).toFixed(1) + "," + (H - 18) + " L" + x(t0).toFixed(1) + "," + (H - 18) + " Z";
    var m = TREND_METRICS[metric] || TREND_METRICS.cpu;
    var yl = [hi, (hi + lo) / 2, lo].map(function (v, i) {
      var yy = [PAD + 4, H / 2 - 4, H - 22][i];
      return '<text x="' + PAD + '" y="' + yy + '" font-size="10" fill="currentColor" opacity="0.55">' + esc(m.fmt(v)) + '</text>';
    }).join("");
    var xl = [0, 0.25, 0.5, 0.75, 1].map(function (f, i) {
      var t = t0 + (t1 - t0) * f;
      var lx = i === 0 ? PAD : i === 4 ? W - PAD - 28 : x(t) - 14;
      return '<text x="' + lx.toFixed(0) + '" y="' + (H - 3) + '" font-size="10" fill="currentColor" opacity="0.55">' + (i === 4 ? "现在" : fmtClock(t)) + '</text>';
    }).join("");
    return '<line x1="' + PAD + '" y1="' + (H - 18) + '" x2="' + (W - PAD) + '" y2="' + (H - 18) + '" stroke="currentColor" stroke-width="0.5" opacity="0.2"/>' +
      '<path d="' + esc(area) + '" fill="' + m.color + '" opacity="0.12"/>' +
      '<path d="' + esc(line) + '" fill="none" stroke="' + m.color + '" stroke-width="2"/>' + yl + xl;
  }

  function isOnline(n) {
    var rec = latest[n.uuid];
    if (!rec || !rec.updated_at) return false;
    return Date.now() - new Date(rec.updated_at).getTime() < 30000;
  }

  // ---- rendering: cards are created once, then updated in place ----
  function setText(el, text) { if (el && el.textContent !== text) el.textContent = text; }

  function fill(card, node) {
    var q = function (f) { return card.querySelector('[data-f="' + f + '"]'); };
    var rec = latest[node.uuid];
    var online = isOnline(node);
    card.classList.toggle("is-online", online);
    card.classList.toggle("is-offline", !online);
    // 标题国旗：用国旗图片（Windows 不渲染国旗 emoji，只显示字母）
    var flagEl = q("flag");
    var rcode = regionCode(node.region || node.group || "");
    if (/^[A-Z]{2}$/.test(rcode)) {
      var flagHtml = '<img src="https://flagcdn.com/w80/' + rcode.toLowerCase() + '.png" alt="' + rcode + '">';
      if (flagEl.innerHTML !== flagHtml) flagEl.innerHTML = flagHtml;
    } else {
      setText(flagEl, regionFlag(node.region || node.group || ""));
    }
    setText(q("name"), node.name || node.uuid.slice(0, 8));
    // 卡片头：系统 · 核心数（例如 "Alpine Linux v3.23 · 2C"），下面是脱敏 IP。
    setText(q("osLine"), [node.os, node.cpu_cores ? node.cpu_cores + "C" : ""].filter(Boolean).join(" · ") || "—");
    var v4 = q("ipv4Line"), v6 = q("ipv6Line");
    if (node.ipv4) { v4.hidden = false; setText(v4, maskIPv4(node.ipv4)); } else { v4.hidden = true; }
    if (node.ipv6) { v6.hidden = false; setText(v6, maskIPv6(node.ipv6)); } else { v6.hidden = true; }
    if (rec) {
      setText(q("tcpConns"), String(rec.connections.tcp));
      setText(q("udpConns"), String(rec.connections.udp));
      setText(q("procs"), String(rec.process));
    }
    // 地区显示代码（HK / SG），不是国旗 emoji。
    var region = regionCode(node.region || node.group || "");
    if (region) { q("region").hidden = false; setText(q("region"), region); }
    var st = q("status");
    st.classList.toggle("online", online);
    setText(q("statusText"), online ? "在线" : "离线");

    var cpu = smoothCpu(node.uuid);
    setText(q("cpuVal"), cpu == null ? "—" : cpu.toFixed(1) + "%");
    q("cpuArc").style.strokeDashoffset = String(251.33 * (1 - (cpu == null ? 0 : cpu / 100)));

    if (rec) {
      setText(q("memVal"), fmtGB(rec.ram.used) + " / " + fmtGB(rec.ram.total));
      segBar(q("memFill"), pct(rec.ram.used, rec.ram.total), "#8b5cf6");
      setText(q("swapVal"), rec.swap.total ? fmtGB(rec.swap.used) + " / " + fmtGB(rec.swap.total) : "0.00 G / 0.00 G");
      segBar(q("swapFill"), pct(rec.swap.used, rec.swap.total), "#e11d48");
      setText(q("diskVal"), fmtGB(rec.disk.used) + " / " + fmtGB(rec.disk.total));
      segBar(q("diskFill"), pct(rec.disk.used, rec.disk.total), "#f59e0b");
      setText(q("txRate"), fmtSpeed(rec.network.up));
      setText(q("rxRate"), fmtSpeed(rec.network.down));
      setText(q("netOut"), fmtGB(rec.network.totalUp));
      setText(q("netIn"), fmtGB(rec.network.totalDown));
      setText(q("load"), rec.load ? rec.load.load1.toFixed(2) : "—");
      setText(q("uptime"), fmtUptime(rec.uptime));
    } else {
      setText(q("memVal"), "— / " + fmtGB(node.mem_total));
      setText(q("swapVal"), node.swap_total ? "— / " + fmtGB(node.swap_total) : "0.00 G / 0.00 G");
      setText(q("diskVal"), "— / " + fmtGB(node.disk_total));
      setText(q("txRate"), "—"); setText(q("rxRate"), "—");
      setText(q("netOut"), "—"); setText(q("netIn"), "—");
      setText(q("load"), "—"); setText(q("uptime"), "—");
    }
    // 性能趋势：默认隐藏，点服务器名字或 CPU 大圆圈展开/收起。
    // 收起时不拉数据也不画图，展开了才渲染。
    var trendEl = q("trend");
    var toggleTrend = function () { trendOpen[node.uuid] = !trendOpen[node.uuid]; render(); };
    q("name").parentElement.onclick = toggleTrend;
    q("cpuGauge").onclick = toggleTrend;
    trendEl.hidden = !trendOpen[node.uuid];
    if (trendOpen[node.uuid]) {
    var ts = trendState[node.uuid] || (trendState[node.uuid] = { metric: "cpu", range: "live" });
    var m = TREND_METRICS[ts.metric] || TREND_METRICS.cpu;
    q("trendRanges").querySelectorAll(".trend-pill").forEach(function (btn) {
      btn.classList.toggle("active", btn.getAttribute("data-range") === String(ts.range));
      btn.onclick = function () {
        var r = btn.getAttribute("data-range");
        ts.range = r === "live" ? "live" : Number(r);
        if (ts.range !== "live") {
          var c = (trendCache[node.uuid] || {})[ts.range];
          if (!c || !c.at || Date.now() - c.at > 4 * 60 * 1000) fetchTrend(node.uuid, ts.range);
        }
        render();
      };
    });
    q("trendMetrics").querySelectorAll(".trend-tab").forEach(function (btn) {
      btn.classList.toggle("active", btn.getAttribute("data-metric") === ts.metric);
      btn.onclick = function () { ts.metric = btn.getAttribute("data-metric"); render(); };
    });
    var tStats = q("trendStats"), tSvg = q("trendSvg"), tHint = q("trendHint");
    var pts = trendPoints(node.uuid, node, ts.metric, ts.range);
    if (ts.range !== "live" && !(trendCache[node.uuid] || {})[ts.range]) {
      // 第一次切到 1 小时以上：还没拉到数据，先显示加载中，拉到后 render() 重画。
      fetchTrend(node.uuid, ts.range);
      tHint.hidden = false; tHint.textContent = "加载中…";
      tSvg.innerHTML = "";
      setText(tStats, "当前 — · 平均 — · 最大 — · 最小 —");
    } else if (!pts.length) {
      tHint.hidden = false; tHint.textContent = "暂无数据";
      tSvg.innerHTML = "";
      setText(tStats, "当前 — · 平均 — · 最大 — · 最小 —");
    } else {
      tHint.hidden = true;
      var lastV = pts[pts.length - 1].v;
      var sum = 0, mn = Infinity, mx = -Infinity;
      pts.forEach(function (p) { sum += p.v; if (p.v < mn) mn = p.v; if (p.v > mx) mx = p.v; });
      var sig = ts.metric + "|" + ts.range + "|" + pts.length + "|" + pts[pts.length - 1].t + "|" + lastV.toFixed(4);
      if (sig !== trendSig[node.uuid]) {
        trendSig[node.uuid] = sig;
        tStats.innerHTML = '<span class="ts-k">当前</span> ' + esc(m.fmt(lastV)) +
          ' · <span class="ts-k">平均</span> ' + esc(m.fmt(sum / pts.length)) +
          ' · <span class="ts-k">最大</span> ' + esc(m.fmt(mx)) +
          ' · <span class="ts-k">最小</span> ' + esc(m.fmt(mn));
        tSvg.innerHTML = trendChartSVG(pts, ts.metric);
      }
    }
    }

    // 计费：总流量 / 到期时间 / 价格优先读 Komari 节点本身的设置，
    // 主题设置 nodeSettings 里填了就覆盖；带宽和重置日 Komari 里没有，只能从主题设置读。
    var bill = q("billing");
    var extra = nodeSettings[node.name] || {};
    var trafficLimit = extra.trafficLimitGB != null ? extra.trafficLimitGB * 1073741824 : (node.traffic_limit || 0);
    var expiresVal = extra.expires || node.expired_at;
    var priceText = extra.price != null ? extra.price : null;
    if (priceText == null && node.price) {
      var cycle = node.billing_cycle === 30 ? " · 月付" : node.billing_cycle === 90 ? " · 季付" : node.billing_cycle === 365 ? " · 年付" : node.billing_cycle ? " · " + node.billing_cycle + "天" : "";
      priceText = (node.currency || "¥") + Number(node.price).toFixed(2) + cycle;
    }
    var hasBilling = trafficLimit > 0 || expiresVal || extra.bandwidthMbps != null || extra.resetDay != null;
    bill.hidden = !hasBilling;
    // 价格不放在计费区里，改成卡片头右上角的绿色小 pill（€11.88/年那种）。
    var pricePill = q("pricePill");
    if (priceText) { pricePill.hidden = false; setText(pricePill, priceText); } else { pricePill.hidden = true; }
    if (hasBilling) {
      setText(q("expires"), fmtDate(expiresVal));
      setText(q("resetDay"), extra.resetDay != null ? String(extra.resetDay) : "—");
      setText(q("bandwidth"), extra.bandwidthMbps != null ? extra.bandwidthMbps + " Mbps" : "—");
      // 周期流量：手动填了已用流量就用手动的；没填就按统计方式从接口数里算
      // （both = 上传+下载，up = 只算上传，down = 只算下载；默认 both）。
      var tot = null;
      if (extra.usedGB != null && extra.usedGB > 0) {
        tot = extra.usedGB * 1073741824;
      } else if (rec) {
        var up = rec.network.totalUp || 0, down = rec.network.totalDown || 0;
        var mode = normTrafficMode(extra.trafficMode);
        tot = mode === "up" ? up : mode === "down" ? down : up + down;
      }
      // 标签显示“剩余 X · N天后重置”，没设总流量就是 ∞；值是“已用 / 总量”。
      var days = extra.resetDay != null ? daysUntilReset(extra.resetDay) : null;
      var remain = (trafficLimit > 0 && tot != null) ? fmtBytes(Math.max(0, trafficLimit - tot)) : "∞";
      setText(q("trafficLabel"), "剩余 " + remain + (days != null ? " · " + days + "天后重置" : ""));
      if (trafficLimit > 0) {
        setText(q("trafficVal"), tot != null ? fmtBytes(tot) + " / " + fmtBytes(trafficLimit) : "— / " + fmtBytes(trafficLimit));
        segBar(q("trafficFill"), tot != null ? pct(tot, trafficLimit) : null, "#10b981");
      } else if (tot != null) {
        setText(q("trafficVal"), fmtBytes(tot) + " / ∞");
        segBar(q("trafficFill"), null, "#10b981");
      } else {
        setText(q("trafficVal"), "—");
        segBar(q("trafficFill"), null, "#10b981");
      }
    }

    // 当前延迟（24小时）：只在 ping 数据真的变了才重画 chips，否则卡片高度不动。
    // 点标题或任意一个 chip 展开/收起 24 小时完整时间线。
    var pingSec = q("pingSection");
    var pingsEl = q("pings");
    var hint = q("pingHint");
    var timelineEl = q("pingTimeline");
    var toggleBtn = q("pingToggle");
    pingSec.hidden = false;
    var pingOpen = !!pingExpanded[node.uuid];
    setText(toggleBtn, pingOpen ? "当前延迟 ▴" : "当前延迟 ▾");
    toggleBtn.onclick = function () {
      pingExpanded[node.uuid] = !pingExpanded[node.uuid];
      render();
    };
    timelineEl.hidden = !pingOpen;
    var pings = pingData[node.uuid] || {};
    var series = pingSeries[node.uuid] || {};
    var sig = (pingLoaded ? "1" : "0") + "|" + JSON.stringify(pings) + "|" + JSON.stringify(Object.keys(series).map(function (id) {
      var pp = series[id].points || [];
      var last = pp[pp.length - 1];
      return pp.length + ":" + (last ? last.t + ":" + last.v : "");
    }));
    if (sig !== pingSig[node.uuid]) {
      pingSig[node.uuid] = sig;
      pingsEl.innerHTML = "";
      var ids = Object.keys(pings);
      if (ids.length) {
        hint.hidden = true;
        var COLORS = ["#2563eb", "#16a34a", "#f59e0b", "#9333ea", "#dc2626", "#0891b2"];
        ids.forEach(function (id, idx) {
          var p = pings[id];
          var task = document.createElement("div");
          task.className = "ping-task";
          var chip = document.createElement("button");
          chip.type = "button";
          var bad = p.latency == null || p.loss > 5;
          var warn = !bad && (p.latency > 100 || p.loss > 0);
          chip.className = "chip chip-btn" + (bad ? " bad" : warn ? " warn" : "");
          chip.innerHTML = '<span class="chip-name"><span class="chip-dot" style="background:' + COLORS[idx % COLORS.length] + '"></span>' + esc(p.name) + '</span>' +
            '<span class="chip-lat">' + (p.latency == null ? "超时" : p.latency.toFixed(1) + " ms") + '</span>' +
            '<span class="chip-loss' + (p.loss > 0 ? " has-loss" : "") + '">' + p.loss.toFixed(1) + "% 丢包" + '</span>';
          chip.addEventListener("click", function () {
            pingExpanded[node.uuid] = !pingExpanded[node.uuid];
            render();
          });
          task.appendChild(chip);
          pingsEl.appendChild(task);
        });
        // 所有监测合一张图：每个任务一条折线，无填充阴影，
        // 尺度按全部任务当日最高/最低，悬停/触摸显示当时各任务延迟。
        var wins = ids.map(function (id) {
          var s = series[id];
          var cutoff = Date.now() - 24 * 60 * 60 * 1000;
          var winPts = ((s && s.points) || []).filter(function (pt) { return pt.t >= cutoff; });
          return { id: id, s: s, win: winPts.length ? winPts : ((s && s.points) || []).slice(-60) };
        }).filter(function (w) { return w.win.length; });
        if (wins.length) {
          var lo = Infinity, hi = -Infinity;
          wins.forEach(function (w) {
            w.win.forEach(function (pt) {
              if (pt.v != null && pt.v >= 0) { lo = Math.min(lo, pt.v); hi = Math.max(hi, pt.v); }
            });
            // 尺度只按近 60 分钟本身，段子小，稳定线路的波动也看得出来。
          });
          if (!isFinite(lo)) { lo = 0; hi = 1; }
          var padV = Math.max(2, (hi - lo) * 0.15);
          hi += padV; lo = Math.max(0, lo - padV);
          var W = 300, H = 70, PAD = 4;
          var n = Math.max.apply(null, wins.map(function (w) { return w.win.length; }));
          var X = function (i) { return n < 2 ? W / 2 : PAD + i * (W - PAD * 2) / (n - 1); };
          var Y = function (v) { return H - PAD - (v - lo) / (hi - lo) * (H - PAD * 2); };
          var grid = "";
          for (var gi = 0; gi <= 4; gi++) {
            var gy = (PAD + gi * (H - PAD * 2) / 4).toFixed(1);
            grid += '<line x1="0" y1="' + gy + '" x2="' + W + '" y2="' + gy + '" stroke="rgba(100,116,139,0.18)" stroke-width="1" stroke-dasharray="3 3"/>';
          }
          var paths = wins.map(function (w) {
            var idx = ids.indexOf(w.id);
            var off = n - w.win.length;
            var wv = w.win.filter(function (pt) { return pt.v != null && pt.v >= 0; })
                          .map(function (pt) { return pt.v; });
            var wlo = wv.length ? Math.min.apply(null, wv) : 0;
            var whi = wv.length ? Math.max.apply(null, wv) : 1;
            var wp = Math.max(2, (whi - wlo) * 0.15);
            whi += wp; wlo = Math.max(0, wlo - wp);
            var d = "", pen = false, dots = "", lastY = H / 2;
            w.win.forEach(function (pt, i) {
              if (pt.v == null || pt.v < 0) {
                pen = false;
                dots += '<circle cx="' + X(i + off).toFixed(1) + '" cy="' + lastY.toFixed(1) + '" r="3" fill="#dc2626"/>';
                return;
              }
              var y = H - PAD - (pt.v - wlo) / (whi - wlo) * (H - PAD * 2);
              lastY = y;
              d += (pen ? "L" : "M") + X(i + off).toFixed(1) + "," + y.toFixed(1) + " ";
              pen = true;
            });
            return '<path d="' + d + '" fill="none" stroke="' + COLORS[idx % COLORS.length] + '" stroke-width="1.6" stroke-linejoin="round" stroke-linecap="round"/>' + dots;
          }).join("");
          var fmtT = function (t) {
            var d = new Date(t);
            return String(d.getHours()).padStart(2, "0") + ":" + String(d.getMinutes()).padStart(2, "0");
          };
          var baseWin = wins[0].win;
          var xLabels = '<span>' + fmtT(baseWin[0].t) + '</span><span>' +
            fmtT(baseWin[Math.floor(baseWin.length / 2)].t) + '</span><span>' + fmtT(baseWin[baseWin.length - 1].t) + '</span>';
          var ticks = "";
          for (var ti = 0; ti <= 4; ti++) ticks += '<span>' + Math.round(hi - (hi - lo) * ti / 4) + '</span>';
          var waveEl = document.createElement("div");
          waveEl.className = "ping-wave";
          waveEl.innerHTML = '<span class="wave-axis">' + ticks + '</span>' +
            '<span class="wave-main"><svg viewBox="0 0 ' + W + ' ' + H + '" preserveAspectRatio="none">' +
            grid + paths + '</svg>' +
            '<span class="wave-x">' + xLabels + '</span></span>';
          var tip = document.createElement("span");
          tip.className = "wave-tip";
          tip.hidden = true;
          waveEl.appendChild(tip);
          var showTip = function (clientX) {
            var rect = waveEl.getBoundingClientRect();
            var ratio = (clientX - rect.left) / rect.width;
            var idx = Math.max(0, Math.min(n - 1, Math.round(ratio * (n - 1))));
            var lines = wins.map(function (w) {
              var pt = w.win[idx - (n - w.win.length)];
              if (!pt) return null;
              return { t: pt.t, text: pings[w.id].name + " " + (pt.v == null || pt.v < 0 ? "超时" : pt.v + " ms") };
            }).filter(Boolean);
            if (!lines.length) return;
            tip.innerHTML = fmtT(lines[0].t) + "<br>" + lines.map(function (l) { return esc(l.text); }).join("<br>");
            tip.hidden = false;
            tip.style.left = Math.max(0, Math.min(rect.width - 110, clientX - rect.left - 30)) + "px";
          };
          waveEl.addEventListener("mousemove", function (e) { showTip(e.clientX); });
          waveEl.addEventListener("mouseleave", function () { tip.hidden = true; });
          waveEl.addEventListener("touchstart", function (e) { showTip(e.touches[0].clientX); }, { passive: true });
          waveEl.addEventListener("touchmove", function (e) { e.preventDefault(); showTip(e.touches[0].clientX); }, { passive: false });
          waveEl.addEventListener("touchend", function () { tip.hidden = true; });
          pingsEl.appendChild(waveEl);
        }
      } else if (!pingLoaded) {
        // 延迟数据还没拉到过：别写“没有参与任务”，那是错的，先显示加载中。
        hint.hidden = false;
        hint.textContent = "延迟数据加载中…";
      } else {
        hint.hidden = false;
        hint.textContent = pingTasks.length ? "这个节点没有参与任何延迟监测任务" : "未设置延迟监测任务";
      }
      // 完整时间线：每个任务一张图，平均 / 最低 / 最高 / 丢包都是 24 小时内的。
      timelineEl.innerHTML = "";
      ids.forEach(function (id) {
        var s = (pingLong[node.uuid] && pingLong[node.uuid][id]) || series[id];
        if (!s || !s.points.length) return;
        var wrap = document.createElement("div");
        wrap.className = "ping-chart";
        var firstT = s.points[0].t, lastT = s.points[s.points.length - 1].t;
        wrap.innerHTML =
          '<div class="ping-chart-title"><span class="chip-name">' + esc(s.name) + '</span>' +
          '<span>平均 ' + (s.avg != null ? Number(s.avg).toFixed(0) + " ms" : "—") +
          ' · 最低 ' + (s.min != null ? s.min + " ms" : "—") +
          ' · 最高 ' + (s.max != null ? s.max + " ms" : "—") +
          ' · 丢包 ' + (s.loss != null ? Number(s.loss).toFixed(1) + "%" : "—") + '</span></div>' +
          pingChartSVG(s) +
          '<div class="ping-chart-range">' + fmtDayClock(firstT) + ' – ' + fmtDayClock(lastT) + ' · 共 ' + s.points.length + ' 个点 · 红点 = 超时</div>';
        timelineEl.appendChild(wrap);
      });
    }
  }

  function render() {
    emptyEl.hidden = nodes.length !== 0;
    var key = (grouped ? "g:" : "f:") + nodes.map(function (n) { return n.uuid; }).join(",");
    if (key !== layoutKey) {
      // Node list / grouping changed: rebuild layout once.
      layoutKey = key;
      grid.innerHTML = "";
      cards = {};
      var groups = {};
      var order = [];
      nodes.forEach(function (n) {
        var gk = grouped ? (n.region || n.group || "其他") : "__all__";
        if (!groups[gk]) { groups[gk] = []; order.push(gk); }
        groups[gk].push(n);
      });
      order.forEach(function (gk) {
        if (grouped) {
          var h = document.createElement("h3");
          h.className = "region-title";
          h.textContent = gk;
          grid.appendChild(h);
        }
        groups[gk].forEach(function (n) {
          var card = tpl.content.firstElementChild.cloneNode(true);
          cards[n.uuid] = card;
          grid.appendChild(card);
        });
      });
    }
    nodes.forEach(function (n) { if (cards[n.uuid]) fill(cards[n.uuid], n); });
  }

  // ---- init ----
  getJSON("/api/public").then(function (pub) {
    if (pub && pub.sitename) {
      if (siteNameEl) siteNameEl.textContent = pub.sitename;
      document.title = pub.sitename;
    }
    var s = pub && pub.theme_settings;
    if (s) {
      if (typeof s.dataUpdateInterval === "number" && s.dataUpdateInterval >= 1) intervalSec = s.dataUpdateInterval;
      if (s.groupByRegion) { grouped = true; groupBtn.setAttribute("aria-pressed", "true"); groupBtn.textContent = "按地区分组"; }
      if (s.nodeSettings != null) nodeSettings = parseNodeSettings(s.nodeSettings);
      // 主题设置里按节点单独填的计费项（总流量 / 价格 / 到期 / 带宽 / 重置日）优先于 JSON。
      applySimpleBilling(s);
    }
  }).catch(function () {}).then(function () {
    // 先拉节点列表，拿到之后再拉延迟：refreshPing 依赖 nodes，
    // 在 nodes 还是空数组时调用会什么都拉不到。
    refresh().then(function () { refreshPing().then(function(){ refreshPing(6); }); });
    if (timer) clearInterval(timer);
    timer = setInterval(refresh, intervalSec * 1000);
    if (pingTimer) clearInterval(pingTimer);
    var pingTick = 0;
    pingTimer = setInterval(function () {
      pingTick++;
      if (pingTick % 10 === 0) { refreshPing().then(function(){ refreshPing(6); }); refreshTrends(); } // 每 5 分钟全量
      else refreshPing(6); // 每 30 秒轻量实时刷新延迟
    }, 30000);
  });
})();
