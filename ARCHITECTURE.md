# Architecture · xiaoer-ask

Press **Option+A** while reading anything → AI sees your screen → instant answer in a floating panel.

## Trigger flow

```
Option+A
 ↓ Hammerspoon (~/.hammerspoon/init.lua dofile xiaoer-ask.lua)
 ↓ grabSelection — AX AXSelectedText → clipboard (changeCount + poll ≤500ms)
 ↓ scripts/capture-context.sh
 │   ├─ ALWAYS screencapture first, unconditionally (see "Always screenshot")
 │   └─ then, as *extra* text context:
 │        Browser → AppleScript URL → readability / WeChat UA spoof
 │        Editor  → resolve file path from window title → read directly
 ↓ hs.webview floating panel (480x620, RIGHT EDGE, floating level)
 ↓ Hammerspoon injects via navigationCallback didFinishNavigation:
 │   window.XIAOER_CTX / XIAOER_GEMINI / xiaoerClose → window.xiaoerStart()
 ↓ app.js: lookup mode (has selection) vs chat mode
 │   prompts.js       → system instruction (per mode, + whether search is on)
 │   search-policy.js → attach google_search tool or not
 ↓ Lua relays to Gemini 2.5 Flash streamGenerateContent SSE
   (header X-Xiaoer-Backend: google is REQUIRED — see gotchas)
```

Once the panel is open, selecting new text does **not** re-capture: Lua injects only
`window.XIAOER_CTX.selection` (tens of bytes) and re-renders. See "Capture once, reuse".

## Two UX modes

- **Lookup mode** (selection exists): top shows `[释义] xxx` → auto-fires "explain xxx" → streaming answer → "[C] continue asking" button at bottom → click to enter chat mode
- **Chat mode** (no selection / after continue): input box visible, free-form Q&A

## Persistent panel (v1.5+)

Once the panel is open, Option+A doesn't open a second one — it **refreshes context in place**:
- New selection → auto-explain in same conversation (with `📍 switched → app` divider)
- No selection → re-capture screenshot, wait for user question
- Mouse drag selection while panel is open → **auto-watch eventtap captures it and refreshes**, no need to press Option+A

## Send-time recapture

When user submits in chat input, JS asks Lua to silently re-capture the current screen first, so the AI always sees the latest state. Chip flashes "JUST CAPTURED" for 1.8s as feedback.

## Why this stack

- **LLM = Gemini 2.5 Flash**: native multimodal (feeds raw screenshot, no OCR layer needed), fast, cheap, free tier covers daily use
- **UI = Hammerspoon `hs.webview`**: zero new dependencies if you already use Hammerspoon
- **context = bash**: app detection + AppleScript + curl all native shell terrain
- **No build step**: pure HTML/CSS/JS, edit and reload

## Always screenshot

`capture-context.sh` takes a screenshot **unconditionally, before any app branching** —
it is not a fallback. The selected word is often inside a diagram, table, code block,
PDF or slide; text-only context cannot show what the user is actually looking at.
Extracted page text is kept as *additional* context (screenshot = "see", text = "exact").

## Capture once, reuse

The screenshot is taken when the panel opens and reused for subsequent selections.
Re-capturing per selection was slow (~2MB each), dirty (the panel itself ends up in the
shot) and pointless (same page). A fresh capture happens only on: another Option+A, or
the webview's pre-send `recapture` request.

## Key gotchas (learned the hard way)

- **`X-Xiaoer-Backend: google` is required on the LLM request.** Without it the request
  goes to the metering gateway's default relay backend, which does **not** support Google
  Search grounding: the tool is attached, the request returns 200, but nothing is actually
  searched and the model replies "I can't search". Same request, header the only difference:
  without → no `groundingMetadata`, hallucinated answer; with → real grounded answer.
- **Lua encodes an empty table as `[]`.** Google's schema requires `google_search` to be an
  **object** `{}`, so the encoded JSON must be patched or every search request 400s.
- **Never `hs.json.decode` the context JSON in Lua.** It is ~2MB (base64 screenshot);
  decoding it on Hammerspoon's main thread hangs `showWebview` — the panel simply never
  appears. Pass the selection through as a tiny separate payload instead.
- **Don't walk the AX tree looking for `AXSelectedText`.** AX calls run on the main thread
  and can block for minutes on some apps, freezing every other Hammerspoon hotkey. Read the
  focused element only, then fall back to clipboard.
- **Clipboard baseline must be taken on mouse-DOWN, not mouse-up.** Terminals and some
  editors copy-on-select, so by mouse-up the clipboard has already changed; using mouse-up
  as the baseline makes a successful grab look like a failure.
- **Never background `hs -c` calls.** Overlapping IPC requests wedge the CLI
  (`hs.ipc: already recursing, refusing request`) and every later call silently fails.
- Panel must **not** be screen-centred: it then covers the reading area and swallows the
  user's own drag-selections (`isInsideWebview` skips them).
- `hs.webview:allowTextEntry(true)` **must** be set or textareas don't accept keyboard input (default false)
- Hammerspoon is `LSUIElement` → its windows don't auto-activate → must explicitly `hsApp:activate(true)` after `:show()` for textareas to receive focus
- `-webkit-app-region: drag` doesn't work in Hammerspoon's WKWebView (Electron-specific) — must use native `titled` window for drag

## Debug entry points

- Log: `tail -f /tmp/xiaoer-ask.log` (Hammerspoon + capture-context both write here)
- Last screenshot: `tmp/last-shot.png`
- Last context: `tmp/last-context.json`
- WebView console: right-click → Inspect Element (developerExtras enabled)
- Manual trigger: `hs -c "xiaoerAsk.trigger()"`
- Manual close: `hs -c "xiaoerAsk.close()"`
- Run JS inside the panel: `hs -c 'xiaoerAsk.eval([[ask("...")]])'`
  (drive the real chain yourself instead of asking the user to retry)
- Prompt eval harness: `node tests/eval-lookup.js "selected term"` — real screenshot,
  real prompt, real API, answer printed to stdout. Use it before shipping prompt changes.
- Request/response probes in the log: `llm: 发出 N 字节，搜索工具=有/无` and
  `llm: 回 200，联网检索=有/无` (metadata only — answers are never logged, by design)
- ⚠️ Run `hs -c` calls **sequentially**; backgrounding them wedges the IPC channel.

## File layout

```
xiaoer-ask/
├── README.md
├── LICENSE
├── ARCHITECTURE.md           (this file)
├── .env.example
├── .gitignore
├── hammerspoon/
│   └── xiaoer-ask.lua        (hotkey + panel mgmt + auto-watch + window drag)
├── scripts/
│   └── capture-context.sh    (app detect + URL extract + screencap → JSON)
├── webview/
│   ├── index.html            (chat UI structure)
│   ├── app.js                (Gemini SSE streaming + modes + animations)
│   ├── prompts.js            (system instructions — UMD, loadable in Node)
│   ├── search-policy.js      (when to attach the google_search tool — UMD)
│   └── style.css             (electric blue + cream + lemon yellow theme)
├── tests/
│   ├── test-product-spec.js  (the five product guarantees; run with node)
│   ├── test-search-policy.js (search-vs-explain routing)
│   └── eval-lookup.js        (manual prompt eval — real screenshot + real API)
└── tmp/                      (runtime captures, gitignored)

`prompts.js` / `search-policy.js` are UMD so the same file runs in the WebView and in
Node — prompt and routing changes can be tested outside the browser instead of shipped
on a guess.
```

## Editing tips

- Modified `webview/*` → just close + reopen panel (Esc → Option+A); files reload from disk
- Modified `hammerspoon/xiaoer-ask.lua` → `hs -c 'hs.reload()'`
- Modified `scripts/capture-context.sh` → no reload needed (spawned fresh each time)
