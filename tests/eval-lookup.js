#!/usr/bin/env node
// 提示词离线评测台（手动跑，会真调 API，不进自动测试循环）。
//
// 为什么要有它：提示词以前直接写死在 app.js 里，改完只能上线让 Jane 当测试员，
// 好不好全靠猜。这个脚本用**真截图 + 真提示词 + 真 API**跑一遍，把答案打出来，
// 改提示词时先在这儿看效果。
//
// 用法：
//   node tests/eval-lookup.js "划选的词"              # 现场截屏
//   node tests/eval-lookup.js "划选的词" --shot a.png  # 用指定图
//   node tests/eval-lookup.js "词" --chat "追问内容"   # 测对话模式
//
// 答案只打到 stdout，**不写任何日志文件** —— Jane 的产品原则是「阅后即焚，
// 对话不存档」，评测台也不许破这条。
const { execFileSync } = require("child_process");
const fs = require("fs");
const os = require("os");
const path = require("path");
const prompts = require("../webview/prompts.js");

const args = process.argv.slice(2);
const selection = args[0];
if (!selection) {
  console.error("用法: node tests/eval-lookup.js \"划选的词\" [--shot 图片] [--chat 追问]");
  process.exit(1);
}
const shotArg = args.includes("--shot") ? args[args.indexOf("--shot") + 1] : null;
const chatQ = args.includes("--chat") ? args[args.indexOf("--chat") + 1] : null;

// ── 1. 拿截图（复刻 capture-context.sh 的「永远先截图」）────────────
const shot = shotArg || path.join(os.tmpdir(), "xiaoer-eval-shot.png");
if (!shotArg) {
  execFileSync("screencapture", ["-x", "-o", shot]);
}
const imgB64 = fs.readFileSync(shot).toString("base64");
const kb = Math.round(fs.statSync(shot).size / 1024);

const ctx = {
  app: "评测台",
  title: shotArg ? path.basename(shot) : "当前屏幕",
  url: "",
  mode: "screenshot",
  text: "",
  selection,
  image_base64: imgB64,
};

// ── 2. 复刻 app.js 的 buildCurrentParts ─────────────────────────────
function buildCurrentParts(question) {
  const parts = [];
  if (ctx.image_base64) {
    parts.push({ inline_data: { mime_type: "image/png", data: ctx.image_base64 } });
    parts.push({ text: `（上方截图：Jane 当前阅读 — ${ctx.app}${ctx.title ? " / " + ctx.title : ""}）\n\n` });
  }
  if (ctx.text) parts.push({ text: `Jane 当前阅读的内容（节选 — ${ctx.app}）：\n"""\n${ctx.text.slice(0, 6000)}\n"""\n\n` });
  if (ctx.selection && ctx.selection.trim()) parts.push({ text: `Jane 划选的文字：「${ctx.selection}」\n\n` });
  parts.push({ text: question || "请直接解释 Jane 划选的文字。" });
  return parts;
}

// ── 3. 走 Jane 本机同一条计量代理链路 ───────────────────────────────
function meterBase() {
  const env = fs.readFileSync(path.join(__dirname, "../.env"), "utf8");
  const m = env.match(/^\s*XIAOER_METER_BASE\s*=\s*(.+)$/m);
  return m ? m[1].trim().replace(/^['"]|['"]$/g, "") : null;
}

function callGemini(body) {
  const out = execFileSync("/usr/bin/curl", [
    "-sS", "--max-time", "90", "-N", "-X", "POST",
    `${meterBase()}/models/gemini-2.5-flash:streamGenerateContent?alt=sse`,
    "-H", "Content-Type: application/json",
    "-H", "X-Xiaoer-Tool: xiaoer-ask-eval",
    "-H", "X-Xiaoer-Backend: google",
    "--data-binary", "@-",
  ], { input: JSON.stringify(body), maxBuffer: 64 * 1024 * 1024 }).toString();

  let acc = "";
  for (const line of out.split("\n")) {
    if (!line.startsWith("data:")) continue;
    const d = line.slice(5).trim();
    if (!d || d === "[DONE]") continue;
    try { acc += JSON.parse(d)?.candidates?.[0]?.content?.parts?.[0]?.text || ""; } catch (e) {}
  }
  return acc;
}

function run(question, isLookup, label) {
  const body = {
    system_instruction: { parts: [{ text: prompts.buildSystemInstruction(ctx, isLookup) }] },
    contents: [{ role: "user", parts: buildCurrentParts(question) }],
    generationConfig: {
      temperature: 0.4,
      maxOutputTokens: isLookup ? 2048 : 8192,
      thinkingConfig: { thinkingBudget: isLookup ? 512 : 2048 },
    },
  };
  const t0 = Date.now();
  const ans = callGemini(body);
  const el = ((Date.now() - t0) / 1000).toFixed(1);
  console.log(`\n${"─".repeat(66)}`);
  console.log(`【${label}】划选「${selection}」  截图 ${kb}KB  ${el}s  答案 ${ans.length} 字`);
  console.log("─".repeat(66));
  console.log(ans.trim() || "(空)");
  return ans;
}

run(null, true, "秒查模式");
if (chatQ) run(chatQ, false, "对话模式追问");
