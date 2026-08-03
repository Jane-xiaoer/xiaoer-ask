#!/usr/bin/env node
// 小耳问问 · 产品规格回归网
//
// Jane 2026-08-02 明确的产品定义（这五条是这个工具的存在理由，改代码不能破）：
//   1. 不管在任何地方唤出来，第一时间截取当前屏幕的图
//   2. 然后划词，问「这个是什么意思」
//   3. 必须结合当前上下文解释，不能只给「这个东西是 XXX」的字典定义，
//      更不能把上下文复述一遍
//   4. 之后可以继续提问、追问，或者让它去搜索
//   5. 目标是把整件事彻底搞明白
//
// ⚠️ 这个文件替代了五个互相矛盾的旧测试。那批测试断言的是
// 「lookup must use a lightweight request shape / must avoid screenshot-heavy
// requests」——即**划词解释时不发截图**。那是上一轮为了绕开本地代理 502 做的
// 妥协，直接违反规格 1+3：看不见画面的模型只能拿文字瞎猜，答出来就像在复述
// 上下文，正是 Jane 抱怨的那个毛病。别再让它回潮。
const assert = require("assert");
const fs = require("fs");
const path = require("path");

const R = (p) => fs.readFileSync(path.join(__dirname, "..", p), "utf8");
const lua = R("hammerspoon/xiaoer-ask.lua");
const app = R("webview/app.js");
const capture = R("scripts/capture-context.sh");
const prompts = R("webview/prompts.js");

// ── 规格 1：永远先截图 ─────────────────────────────────────────────
assert.ok(/^screencapture -x -o "\$SHOT_PATH"/m.test(capture),
  "截图必须在顶层无条件执行，不能藏在某个分支里");
{
  // 截图那行必须出现在浏览器/编辑器分支**之前**
  const shotAt = capture.search(/^screencapture -x -o "\$SHOT_PATH"/m);
  const branchAt = capture.indexOf("# ── 2. 分支：浏览器");
  assert.ok(shotAt > 0 && shotAt < branchAt,
    "截图必须发生在任何 app 分支判断之前（规格：第一时间截图）");
}
assert.strictEqual((capture.match(/screencapture -x -o/g) || []).length, 1,
  "只应有一处截图；多处会重复截屏并可能截到不同瞬间");

// ── 规格 1+3：划词解释必须带上截图 ─────────────────────────────────
assert.ok(app.includes("inline_data: { mime_type: \"image/png\", data: ctx.image_base64 }"),
  "请求里必须带截图");
assert.ok(!app.includes("buildLookupParts"),
  "不许出现「划词专用的无截图轻量请求」——那正是看不懂画面的根源");
assert.ok(!/lightweight|不携带截图/.test(app),
  "不许再引入任何「划词不带图」的路径");

// ── 规格 3：提示词必须逼它结合上下文，且禁止复述 ────────────────────
assert.ok(prompts.includes("当前屏幕的截图"),
  "提示词必须告诉模型它能看见画面");
assert.ok(/复述/.test(prompts) && /✗/.test(prompts),
  "提示词必须把「复述上下文」写成明确的失败模式");
assert.ok(/字典式定义/.test(prompts),
  "提示词必须禁止只给字典定义");
assert.ok(/在她眼前这个具体场景里/.test(prompts),
  "提示词必须要求解释「在当前场景里起什么作用」，这是答案的主体");

// ── 规格 4：追问 + 搜索 ────────────────────────────────────────────
assert.ok(app.includes("function shouldUseGoogleSearch"),
  "必须有联网搜索的判定入口");
assert.ok(app.includes("body.tools = [{ google_search: {} }]"),
  "命中判定时必须挂 google_search 工具");
assert.ok(lua.includes('"google_search":{}'),
  "Lua 必须把空 table 编码出的 [] 修回 {}，否则搜索请求一律 400");
assert.ok(app.includes("const history = []"),
  "必须保留对话历史，追问才能承接上文");

// ── 规格 5：预算要留够，别把回答截断 ───────────────────────────────
// 血泪史：thinking token 和回答 token 共享 maxOutputTokens，1024 太小会把
// 回答砍成几十 token 硬切断。两个数必须一起看。
assert.ok(/maxOutputTokens: isLookupMode \? 2048 : 8192/.test(app),
  "秒查/对话要分别给预算，且都不能小于 2048");
assert.ok(/thinkingBudget: isLookupMode \? 512 : 2048/.test(app),
  "秒查思考预算调小（实测瓶颈在思考不在图），对话保留深挖余量");

// ── 老坑：auto-watch 不许屏蔽 Hermes ───────────────────────────────
assert.ok(!lua.includes('if currentApp == "Hermes" then return end'),
  "auto-watch 不得屏蔽 Hermes 的划词");

// ── 规格 1 延伸：截图在开窗时抓一次，划词复用，不每个词重截 ──────────
// Jane 2026-08-02：「应该在打开这个 Option+A 的时候就自动截图一张，
// 然后划词就知道上下文了」。原来每划一词就重跑一次完整抓取，三个毛病：
// 慢（每词等一次 ~2MB 截图）、脏（那时浮窗已在屏幕上，会把自己截进去）、
// 没必要（还在读同一页）。
assert.ok(lua.includes("local ctxInWebview = false"),
  "必须记录「浮窗里已有画面」，划词才能复用");
// ⚠️ 血泪：曾经在 Lua 里 hs.json.decode 那份 ctx 来换 selection —— 那份 JSON 有
// ~2MB（1.5MB 是 base64 截图），decode/encode 跑在主线程上，直接把 showWebview
// 卡死（日志表现：抓完 ctx 之后再没有 starting auto-watch，浮窗压根不出现）。
// 划词只需要送「划了哪个词」，几十字节，别再去搬那 2MB。
assert.ok(!/json\.decode\(ctxJson\)/.test(lua),
  "不得在 Lua 里解析整份 ctx JSON（~2MB，会卡死主线程）");
assert.ok(/window\.XIAOER_CTX\.selection = payload\.s/.test(lua),
  "划词应只更新 webview 里的 selection 字段，不重传截图");
assert.ok(/refreshContext\(selection, mode, recapture\)/.test(lua),
  "refreshContext 必须支持「复用 vs 强制重抓」两种语义");
assert.ok(lua.includes('refreshContext("", "silent", true)'),
  "webview 发送前请求 recapture 时必须强制重抓（那正是它存在的意义）");
assert.ok(lua.includes("refreshWithSelection(sel)"),
  "auto-watch 划词走复用路径，不强制重抓");

// ── 浮窗不许挡住阅读区 ──────────────────────────────────────────────
// 2026-08-02 实测：浮窗钉在屏幕正中时，Jane 在屏幕中间划词 = 划在浮窗身上，
// upTap 的 isInsideWebview 直接跳过。六次拖拽三次这么废掉，体感「划词没反应」。
assert.ok(!/x = screen\.x \+ \(screen\.w - w\) \/ 2/.test(lua),
  '浮窗不得水平居中——会挡住屏幕中间的阅读区，吃掉划词动作');
assert.ok(/x = screen\.x \+ screen\.w - w - MARGIN/.test(lua),
  '浮窗应靠右贴边，把中间让给阅读');

// ── 必须钉死 google 后端，否则搜索是哑的 ──────────────────────────
// 2026-08-03 实测：不带 X-Xiaoer-Backend: google，请求走花销墙网关的默认后端
// （中转站 relay），relay **不支持 Google Search grounding** —— 挂了工具、请求
// 也 200，但压根没联网，模型回「我没法直接联网搜」。同一请求只差这个头：
//   不带 → 无 groundingMetadata，答「北京八月气温偏冷」（胡说）
//   带   → 有 groundingMetadata，答「雷阵雨 32-33°C」（对）
assert.ok(/\["X-Xiaoer-Backend"\] = "google"/.test(lua),
  '必须钉死 X-Xiaoer-Backend: google，否则联网搜索是哑的');

console.log("product-spec: passed");
