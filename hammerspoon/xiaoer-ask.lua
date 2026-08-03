-- ════════════════════════════════════════════════════════════════
-- 小耳问问 (xiaoer-ask) — Option+A 划词问 AI
-- ════════════════════════════════════════════════════════════════

local M = {}
-- 动态推导项目根目录（脚本自己所在目录的上一级）
local sourcePath = debug.getinfo(1, "S").source:sub(2)  -- 去掉前导 "@"
local PROJECT_DIR = sourcePath:gsub("/hammerspoon/xiaoer%-ask%.lua$", "")
local LOG_PATH    = "/tmp/xiaoer-ask.log"

-- ── 日志 ─────────────────────────────────────────────────────────
local function log(...)
  local f = io.open(LOG_PATH, "a")
  if f then
    f:write(os.date("%H:%M:%S") .. " hs: ")
    for i = 1, select("#", ...) do
      f:write(tostring(select(i, ...)) .. " ")
    end
    f:write("\n")
    f:close()
  end
end

-- ── 读计量代理 base（私有 .env 里的 XIAOER_METER_BASE，gitignore，公开用户没有则官方直连）──
local function readMeterBase()
  local f = io.open(PROJECT_DIR .. "/.env", "r")
  if not f then return nil end
  for line in f:lines() do
    local v = line:match("^%s*XIAOER_METER_BASE%s*=%s*(.+)$")
    if v then f:close(); return (v:gsub("^%s+", ""):gsub("%s+$", ""):gsub("^['\"]", ""):gsub("['\"]$", "")) end
  end
  f:close()
  return nil
end

-- ── 读 Gemini key（按优先级查找；缓存）────────────────────────────
-- 1. 项目本地 .env（公共用户用这条）
-- 2. ~/.shared-skills/api-registry/.env（原作者本地兼容）
-- 3. 系统环境变量 GEMINI_API_KEY
local function readGeminiKey()
  local cached = hs.settings.get("xiaoer_ask_gemini_key")
  if cached and #cached > 10 then return cached end

  local function trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", ""):gsub("^['\"]", ""):gsub("['\"]$", "")) end

  local function parseEnvFile(path)
    local f = io.open(path, "r")
    if not f then return nil end
    for line in f:lines() do
      local v = line:match("^%s*GEMINI_API_KEY%s*=%s*(.+)$")
      if v then f:close(); return trim(v) end
    end
    f:close()
    return nil
  end

  -- 1. 项目本地 .env
  local k = parseEnvFile(PROJECT_DIR .. "/.env")
  -- 2. fallback: 用户全局
  if not k or #k < 10 then
    k = parseEnvFile(os.getenv("HOME") .. "/.shared-skills/api-registry/.env")
  end
  -- 3. fallback: 系统环境
  if not k or #k < 10 then
    k = os.getenv("GEMINI_API_KEY")
  end

  if k and #k > 10 then
    hs.settings.set("xiaoer_ask_gemini_key", k)
    return k
  end
  return nil
end

-- ── 抓选中文本 ───────────────────────────────────────────────────
-- 目标（Jane 的产品规格）：**在任意 app 里**都能拿到划选的文字。
-- 原版只有「模拟 ⌘C」一条路，哪个 app 不吃这一招，工具在那儿就是死的。
-- 现在三层：AX 树搜 → 剪贴板已被 app 自动改（选中即复制）→ 模拟 ⌘C。

-- 只读**焦点元素本身**的 AXSelectedText，不递归遍历子树。
-- ⚠️ 2026-08-02 试过递归搜子树，撤掉了：AX 调用跑在 Hammerspoon 主线程上，
--    在某些 app 的树上会长时间阻塞——实测探测一次超过 90 秒还没回，而且在
--    TextEdit 这种最标准的原生 app 里也没搜出东西。真卡住的话 Jane 的 ⌥F/⌥M/⌥T/
--    桌宠会跟着一起冻。为了划词把整个 Hammerspoon 搭进去，不值。
--    要重开这条路，先解决「AX 调用必须能超时中断」这个前提。
local function grabSelectionAX(appName)
  local front = hs.application.frontmostApplication()
  if not front then return nil end
  local ae = hs.axuielement.applicationElement(front)
  local focused = ae and ae:attributeValue("AXFocusedUIElement")
  if not focused then return nil end
  local ok, sel = pcall(function() return focused:attributeValue("AXSelectedText") end)
  if ok and type(sel) == "string" and sel ~= "" then return sel end
  return nil
end

-- 模拟 ⌘C 抓。baselineCount 传鼠标按下时的 changeCount：
-- 「选中即自动复制」的 app（多数终端）在松手前就把剪贴板改好了，此时再发 ⌘C
-- 是空操作、changeCount 不会再动 —— 拿松手时刻当基线就会误判成「抓不到」，
-- 而文字其实已经在剪贴板里躺着了。
local function grabSelectionClipboard(appName, baselineCount)
  local before = baselineCount or hs.pasteboard.changeCount()
  if hs.pasteboard.changeCount() ~= before then
    local s = hs.pasteboard.readString()
    if s and s ~= "" then
      log(string.format("grab[%s]: app 自己复制了（选中即复制）", appName))
      return s
    end
  end
  local prev = hs.pasteboard.readString()
  local mark = hs.pasteboard.changeCount()
  hs.eventtap.keyStroke({"cmd"}, "c", 20000)   -- 20ms 键程；0 会被部分 app 漏掉
  local waited = 0
  while hs.pasteboard.changeCount() == mark and waited < 500 do
    hs.timer.usleep(20 * 1000)
    waited = waited + 20
  end
  if hs.pasteboard.changeCount() == mark then
    log(string.format("grab[%s]: 等了 %dms 剪贴板没变 —— 该 app 不吃模拟 ⌘C", appName, waited))
    return nil
  end
  local got = hs.pasteboard.readString()
  if prev ~= nil then hs.pasteboard.setContents(prev) end  -- 还原，别污染剪贴板
  if not got or got == "" then
    log(string.format("grab[%s]: 剪贴板变了但读不出文字（可能是图片/富文本）", appName))
    return nil
  end
  log(string.format("grab[%s]: ⌘C 命中 %d 字（%dms）", appName, #got, waited))
  return got
end

local function grabSelection(baselineCount)
  local front = hs.application.frontmostApplication()
  local appName = front and front:name() or "?"
  local sel = grabSelectionAX(appName)
  if sel then
    log(string.format("grab[%s]: AX 命中 %d 字", appName, #sel))
    return sel
  end
  return grabSelectionClipboard(appName, baselineCount) or ""
end

-- ── 调 capture-context.sh ───────────────────────────────────────
local function captureContext(selection)
  local cmd = string.format(
    "%s/scripts/capture-context.sh %s",
    PROJECT_DIR,
    "'" .. (selection or ""):gsub("'", "'\\''") .. "'"
  )
  log("capture cmd len:", #cmd)
  local handle = io.popen(cmd .. " 2>/dev/null")
  if not handle then return nil end
  local out = handle:read("*a")
  handle:close()
  -- 落到 tmp 方便调试
  local f = io.open(PROJECT_DIR .. "/tmp/last-context.json", "w")
  if f then f:write(out); f:close() end
  return out
end

-- ── 浮窗实例（单例） ─────────────────────────────────────────────
local activeWebview = nil
local activeUserContent = nil

-- ── Auto-watch（浮窗开着时自动监听新选中）──────────────────────
local autoTaps = {}      -- 存 eventtap 实例
local mouseDownPos = nil
local lastAutoSel = ""   -- 最近一次 auto 触发的 selection，避免重复触发同一段
-- 鼠标**按下那一刻**的剪贴板状态。必须在按下时就记，不能等松手才记：
-- 终端、部分编辑器是「选中即自动复制」，等松手时剪贴板早就被它改完了，
-- 那时再发 ⌘C 是空操作、changeCount 纹丝不动 → 会被误判成「抓不到选中」，
-- 可文字其实就躺在剪贴板里。（2026-08-02 实测 Otty 就是这样。）
local mouseDownClipCount = nil

-- （已撤回手动窗口拖动 — native title bar 自带拖动）

-- 开窗那一刻抓一张，后续划词复用（Jane 2026-08-02 提的）。
-- 原来每划一个词就重跑一次完整抓取（又一次 3024px 全屏 screencapture + AppleScript），
-- 三个毛病：① 慢，每词等一次 ~2MB 截图；② 脏，那时浮窗已在屏幕上，会把自己截进去；
-- ③ 没必要，还在读同一页。现在：⌥A 时截一张干净的，之后划词只送「划了哪个词」。
-- 需要新画面时才显式重抓：再按 ⌥A，或 webview 发送前请求 recapture。
--
-- 浮窗里是否已经有一份上下文（含截图）。
-- ⚠️ 只记一个布尔，**绝不要在 Lua 这边缓存/解析那份 JSON**：
-- 它有 ~2MB（1.5MB 是 base64 截图），`hs.json.decode/encode` 跑在 Hammerspoon
-- 主线程上，实测会把整个 showWebview 卡死（抓完 ctx 之后再没有 starting auto-watch）。
-- 划词根本不需要重搬这 2MB —— 画面已经在 webview 里了，只要告诉它「划了哪个词」，
-- 几十字节的事。
local ctxInWebview = false

-- mode:    "normal" = 插分隔条 + 可能自动问  /  "silent" = 只更新 ctx（发送前刷新用）
-- recapture: true = 强制重抓画面；false/nil = 复用浮窗里已有的画面，只更新划选词
local function refreshContext(selection, mode, recapture)
  if not activeWebview then return end
  mode = mode or "normal"

  -- 快路径：画面不用换，只把划选的词送过去（几十字节）
  if not recapture and ctxInWebview then
    local selJson = hs.json.encode({ s = selection or "" })
    local js = string.format([[
      (function () {
        var payload = %s;
        if (!window.XIAOER_CTX) return;
        window.XIAOER_CTX.selection = payload.s;
        window.__XIAOER_REFRESH_MODE = "%s";
        if (typeof window.xiaoerRefresh === 'function') window.xiaoerRefresh();
      })();
    ]], selJson, mode)
    activeWebview:evaluateJavaScript(js)
    log("ctx: 复用浮窗里的画面，只更新划选词")
    return
  end

  -- 慢路径：真的要一张新画面
  local ctxJson = captureContext(selection or "")
  if not ctxJson or #ctxJson < 10 then return end
  local js = string.format([[
    window.XIAOER_CTX = %s;
    window.__XIAOER_REFRESH_MODE = "%s";
    if (typeof window.xiaoerRefresh === 'function') {
      window.xiaoerRefresh();
    }
  ]], ctxJson, mode)
  activeWebview:evaluateJavaScript(js)
  ctxInWebview = true
  log("ctx: 重抓画面")
  -- 不抢焦点：不调 :bringToFront / :activate / :focus
end

-- 兼容旧调用名
local function refreshWithSelection(selection)
  refreshContext(selection, "normal")
end

-- 浮窗开着时，鼠标一松就来这儿抓选中。
-- 每道闸原本都是静默 return，「划完没动静」时完全看不出卡在哪，所以逐道记日志
-- （只记发生了什么，不记内容——对话阅后即焚是产品原则）。
local function attemptAutoExplain()
  if not activeWebview then log("auto: 浮窗已关，跳过"); return end

  local sel = grabSelection(mouseDownClipCount)
  if sel == "" then log("auto: 三条路都没抓到选中"); return end
  sel = sel:gsub("^%s+", ""):gsub("%s+$", "")
  if #sel < 2 or #sel > 500 then
    log(string.format("auto: 长度 %d 不在 2..500，跳过", #sel)); return
  end
  if sel == lastAutoSel then log("auto: 跟上次同一段，跳过"); return end
  lastAutoSel = sel
  log("auto-trigger:", sel:sub(1, 40))
  refreshWithSelection(sel)
end

local function isInsideWebview(point)
  if not activeWebview then return false end
  local f = activeWebview:frame()
  return point.x >= f.x and point.x <= f.x + f.w
     and point.y >= f.y and point.y <= f.y + f.h
end

local function startAutoWatch()
  if #autoTaps > 0 then return end  -- 已经在监听
  log("starting auto-watch")

  local downTap = hs.eventtap.new({hs.eventtap.event.types.leftMouseDown}, function(event)
    mouseDownPos = event:location()
    -- 在**开始划**之前记下剪贴板状态，用来识别「选中即自动复制」的 app
    mouseDownClipCount = hs.pasteboard.changeCount()
    return false
  end)

  local upTap = hs.eventtap.new({hs.eventtap.event.types.leftMouseUp}, function(event)
    -- （原来这里还有个 isDraggingWindow 判断，是撤销「手动拖窗口」功能时漏下的
    --   未定义全局，恒为 nil、永不成立，已删。）
    if not mouseDownPos then return false end
    local up = event:location()
    local dx = math.abs(up.x - mouseDownPos.x)
    local dy = math.abs(up.y - mouseDownPos.y)
    mouseDownPos = nil
    -- 不是拖拽（普通点击）→ 跳过
    if dx < 4 and dy < 4 then return false end
    -- 在浮窗内部点的 → 跳过（用户在跟浮窗交互）
    if isInsideWebview(up) then
      log(string.format("tap: 拖了 %.0f×%.0f 但落在浮窗内，跳过", dx, dy)); return false
    end
    log(string.format("tap: 拖了 %.0f×%.0f，0.18s 后抓选中", dx, dy))
    hs.timer.doAfter(0.18, attemptAutoExplain)
    return false
  end)

  -- 双击选词也要捕获
  local dblTap = hs.eventtap.new({hs.eventtap.event.types.leftMouseDoubleClick}, function(event)
    if isInsideWebview(event:location()) then return false end
    log("tap: 双击选词，0.18s 后抓选中")
    hs.timer.doAfter(0.18, attemptAutoExplain)
    return false
  end)

  downTap:start(); upTap:start(); dblTap:start()
  autoTaps = {downTap, upTap, dblTap}
end

local function stopAutoWatch()
  if #autoTaps == 0 then return end
  log("stopping auto-watch")
  for _, t in ipairs(autoTaps) do pcall(function() t:stop() end) end
  autoTaps = {}
  mouseDownPos = nil
  lastAutoSel = ""
end

local function closeWebview()
  stopAutoWatch()
  ctxInWebview = false
  if activeWebview then
    activeWebview:delete()
    activeWebview = nil
  end
  activeUserContent = nil
end

local function showWebview(contextJson, apiKey)
  if activeWebview then closeWebview() end

  -- 屏幕居中，宽 480 高 620
  -- 靠右贴边、垂直居中。**不要放屏幕正中**——
  -- 2026-08-02 实测：浮窗原本钉在正中 480×620，Jane 在屏幕中间划词等于划在浮窗
  -- 身上，auto-watch 的 upTap 判定 isInsideWebview 直接跳过。六次拖拽里三次是这么
  -- 废掉的（日志 `tap: 拖了 350×29 但落在浮窗内，跳过`），体感就是「划词没反应」。
  -- 靠边放，把屏幕中间的阅读区让出来。
  -- screen:frame() 已排除菜单栏和 Dock，贴边不会跑到屏幕外。
  local screen = hs.screen.mainScreen():frame()
  local w, h = 480, 620
  local MARGIN = 24
  local rect = {
    x = screen.x + screen.w - w - MARGIN,
    y = screen.y + (screen.h - h) / 2,
    w = w, h = h,
  }

  -- usercontent：让 JS 可以通过 webkit.messageHandlers 调回 Lua
  activeUserContent = hs.webview.usercontent.new("xiaoer")
  activeUserContent:setCallback(function(msg)
    local body = msg.body
    if type(body) ~= "string" then return end
    if body == "close" then
      closeWebview()
    elseif body == "recapture" then
      -- JS 在发送提问前要求重新抓画面（静默：不插分隔条不自动问）
      log("recapture requested by webview")
      refreshContext("", "silent", true)   -- 显式重抓：发送前要最新画面
    elseif body:sub(1, 4) == "llm:" then
      -- 国内路径：浮窗够不到明文本地代理（WKWebView ATS 拦），直连 Google 又不稳。
      -- 改由 Lua 用 hs.http 走本地花销墙代理（→Clash→Google，可靠 + 透明记账），
      -- 拿到完整 SSE body 注回 window.__xiaoerLLM(id, status, body)。
      local ok, req = pcall(function() return hs.json.decode(body:sub(5)) end)
      if not (ok and req and req.id and req.body) then log("llm: bad payload"); return end
      local function reply(status, payload)
        -- ⚠️ hs.json.encode 只吃 table（不能直接编码字符串）。把参数打包成 table 编码，
        -- 得到的合法 JSON 直接当 JS 对象字面量注入（字符串转义由编码器负责）。
        local js = "window.__xiaoerLLM(" ..
          hs.json.encode({ id = req.id, status = tonumber(status) or 0, body = payload or "" }) .. ")"
        -- 推出当前回调栈再注入，避免 message handler 重入
        hs.timer.doAfter(0, function()
          if activeWebview then activeWebview:evaluateJavaScript(js) end
        end)
      end
      local base = readMeterBase()
      if not base then reply(0, "无本地代理（XIAOER_METER_BASE 未配置）"); return end
      -- 不带 key：花销墙代理会自己追加（带了会变成双 key 被 Google 拒）
      local url = base .. "/models/gemini-2.5-flash:streamGenerateContent?alt=sse"
      -- ⚠️ Lua 的空 table 会被 hs.json.encode 编成 `[]`，而 Google Search 的 schema
      -- 要求 `google_search` 必须是**对象** `{}`。不补这一手，凡是触发联网搜索的
      -- 提问一律 400。（webview 那边写的是 `tools: [{ google_search: {} }]`）
      local requestJson = hs.json.encode(req.body)
        :gsub('"google_search"%s*:%s*%[%s*%]', '"google_search":{}')

      -- 请求侧探针：这一发到底有没有带搜索工具（只记有无，不记内容）
      log(string.format("llm: 发出 %d 字节，搜索工具=%s",
        #requestJson,
        requestJson:find('"google_search":{}', 1, true) and "有" or "无"))

      -- ⚠️ `X-Xiaoer-Backend: google` 必须钉死，别删。
      -- 不带它，请求走花销墙网关的**默认后端（中转站 relay）**，而 relay
      -- **不支持 Google Search grounding** —— 表现就是：挂了 google_search 工具、
      -- 请求也 200，但压根没联网，模型只好回「我没法直接联网搜实时天气」。
      -- 2026-08-03 对照实验（同一请求只差这个头）：
      --   不带 → 无 groundingMetadata，答「北京八月气温偏冷」（胡说）
      --   带   → 有 groundingMetadata，答「雷阵雨，最高 32-33°C」（对）
      -- 顺带 relay 的常规回答质量也差一截，ask 要质量 + 原生流式 + 搜索，走 google。
      hs.http.asyncPost(url, requestJson,
        {
          ["Content-Type"] = "application/json",
          ["X-Xiaoer-Tool"] = "xiaoer-ask",
          ["X-Xiaoer-Backend"] = "google",
        },
        function(status, respBody)
          -- 响应侧探针：groundingMetadata 在才说明真的联网搜了
          log(string.format("llm: 回 %s，联网检索=%s", tostring(status),
            (respBody and respBody:find("groundingMetadata", 1, true)) and "有" or "无"))
          if status ~= 200 then
            log("llm: proxy " .. tostring(status) .. " " .. tostring(respBody and respBody:sub(1, 120)))
          end
          reply(status, respBody)
        end)
    end
  end)

  activeWebview = hs.webview.new(rect, {
    developerExtrasEnabled = true,
  }, activeUserContent)
    -- 纯 titled —— native title bar 白条 + traffic lights 在顶，拖动靠它
    :windowStyle({"titled", "closable", "resizable"})
    :allowTextEntry(true)  -- ⭐ 默认 false，textarea 不能输入！
    :allowGestures(false)
    :allowNewWindows(false)
    :level(hs.drawing.windowLevels.floating)
    :titleVisibility("hidden")
    :shadow(true)
    :closeOnEscape(false)
    :windowCallback(function(action)
      -- 用户点 ✕ / Cmd+W 手动关闭时同步状态
      if action == "closing" then
        stopAutoWatch()
        activeWebview = nil
        activeUserContent = nil
      end
    end)

    :navigationCallback(function(action, _, _, info)
      if action == "didFinishNavigation" then
        -- 注入上下文 + API key + close handler
        local js = string.format([[
          window.XIAOER_CTX = %s;
          window.XIAOER_GEMINI = "%s";
          window.XIAOER_METER_BASE = "%s";
          window.xiaoerClose = function() {
            window.webkit.messageHandlers.xiaoer.postMessage("close");
          };
          // 等 app.js 加载完后调起动入口
          if (typeof window.xiaoerStart === 'function') {
            window.xiaoerStart();
          } else {
            // app.js 还没加载完？再等一帧
            requestAnimationFrame(() => window.xiaoerStart && window.xiaoerStart());
          }
        ]],
          contextJson or "{}",
          (apiKey or ""):gsub('"', '\\"'),
          (readMeterBase() or ""):gsub('"', '\\"')
        )
        activeWebview:evaluateJavaScript(js)
      end
    end)
    :url("file://" .. PROJECT_DIR .. "/webview/index.html")
    :show()
    :bringToFront(true)

  -- 强制 Hammerspoon app 激活 + 窗口聚焦
  -- 必须激活 Hammerspoon app（LSUIElement 不自动抢焦点），否则 textarea 收不到键盘
  hs.timer.doAfter(0.08, function()
    if not activeWebview then return end
    local hsApps = hs.application.applicationsForBundleID("org.hammerspoon.Hammerspoon")
    if hsApps and hsApps[1] then
      hsApps[1]:activate(true)  -- true = bring all windows forward
    end
    local win = activeWebview:hswindow()
    if win then
      win:raise()
      win:focus()
    end
  end)

  -- 浮窗一旦开了 → 启动全局划词监听
  startAutoWatch()
end

-- 暴露 close 方便外部清理
function M.close() closeWebview() end

-- 调试入口：在浮窗里执行任意 JS。用来**自己驱动真实链路**做验证，
-- 而不是改完让 Jane 去试（`.claude/skills/ask-debug/SKILL.md` 的红线）。
--   hs -c 'xiaoerAsk.eval([[ask("搜索一下今天北京天气")]])'
function M.eval(js)
  if not activeWebview then log("eval: 浮窗没开"); return end
  activeWebview:evaluateJavaScript(js)
end

-- ── 把浮窗带到前面 + 激活 Hammerspoon（输入框能用的关键）─────────
local function focusWebview()
  if not activeWebview then return end
  activeWebview:bringToFront(true)
  hs.timer.doAfter(0.05, function()
    if not activeWebview then return end
    local hsApps = hs.application.applicationsForBundleID("org.hammerspoon.Hammerspoon")
    if hsApps and hsApps[1] then hsApps[1]:activate(true) end
    local win = activeWebview:hswindow()
    if win then win:raise(); win:focus() end
  end)
end

-- ── 入口：抓上下文 + 起浮窗 / 刷新已有浮窗 ─────────────────────
function M.trigger()
  log("trigger pressed")

  local apiKey = readGeminiKey()
  if not apiKey then
    hs.alert.show("xiaoer-ask: 找不到 GEMINI_API_KEY")
    log("no api key")
    return
  end

  -- 1. 抓选中（要在浮窗还没抢焦点之前做）
  local selection = grabSelection()
  log("selection:", #selection, "chars")
  -- 同步 auto-watch 的 lastAutoSel，防止手动触发后 mouseUp 又被自动捕获重复触发
  if #selection > 0 then lastAutoSel = selection end

  -- 2. 抓上下文
  hs.alert.closeAll()
  local placeholder = hs.alert.show("👂 抓取阅读上下文…", 5)

  hs.timer.doAfter(0.01, function()
    local ctxJson = captureContext(selection)
    hs.alert.closeSpecific(placeholder)
    if not ctxJson or #ctxJson < 10 then
      hs.alert.show("xiaoer-ask: 抓取失败，看 /tmp/xiaoer-ask.log")
      log("capture returned empty")
      return
    end
    log("ctx json len:", #ctxJson)

    if activeWebview then
      -- 浮窗已开 → 注入新上下文 + 调 refresh，复用同一会话
      log("refreshing existing webview")
      local js = string.format([[
        window.XIAOER_CTX = %s;
        if (typeof window.xiaoerRefresh === 'function') {
          window.xiaoerRefresh();
        }
      ]], ctxJson)
      activeWebview:evaluateJavaScript(js)
      ctxInWebview = true   -- ⌥A 注入的是完整 ctx（含新截图）
      focusWebview()
    else
      -- 浮窗没开 → 新建（showWebview 在 didFinishNavigation 里注入完整 ctx）
      showWebview(ctxJson, apiKey)
      ctxInWebview = true
    end
  end)
end

-- ── 注册热键 ─────────────────────────────────────────────────────
function M.start()
  hs.hotkey.bind({"alt"}, "A", M.trigger)
  log("xiaoer-ask loaded, Option+A bound")
end

-- 自启动
M.start()

-- 暴露成全局，方便 hs CLI 调试
_G.xiaoerAsk = M

return M
