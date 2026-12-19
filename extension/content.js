(() => {
  if (window.__orcaSelectLoaded) return;
  window.__orcaSelectLoaded = true;

  const core = window.OrcaCore;
  if (!core) {
    console.error("[a2orca] core.js 没有加载，扩展装错了？");
    return;
  }

  const isMac = /Mac|iPhone|iPad|iPod/.test(
    (navigator.userAgentData && navigator.userAgentData.platform) ||
      navigator.platform ||
      navigator.userAgent ||
      ""
  );
  const NEW_KEY = isMac ? "⌘Enter" : "Ctrl+Enter";

  let root, shadow, btn, panel, ta, statusEl, selectEl, quoteEl, sendBtn, toastEl;
  let selText = "";
  let selRect = null;
  let isOpen = false;
  let toastTimer = null;
  let currentBot = "";
  let botsReady = false;
  let noBots = false;
  let botsRequestSeq = 0;
  let ui = core.initialState();

  const ICON = `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="8.5"/><circle cx="12" cy="12" r="3"/></svg>`;

  function build() {
    root = document.createElement("div");
    root.setAttribute("data-orca-select", "");
    root.style.cssText =
      "all:initial;position:fixed;top:0;left:0;width:0;height:0;z-index:2147483647;pointer-events:none";
    shadow = root.attachShadow({ mode: "open" });
    shadow.innerHTML = `
      <style>
        :host { all: initial; }
        * { box-sizing: border-box; }
        .btn, .panel {
          font: 13px/1.5 -apple-system, "PingFang SC", "Helvetica Neue", system-ui, sans-serif;
          pointer-events: auto;
        }
        .btn {
          position: fixed; display: flex; align-items: center; gap: 5px;
          padding: 5px 9px 5px 7px; border-radius: 999px;
          border: 1px solid rgba(0,0,0,.14); background: #fff; color: #111;
          box-shadow: 0 3px 14px rgba(0,0,0,.18); cursor: pointer;
          user-select: none; white-space: nowrap;
        }
        .btn:hover { background: #f2f2f4; }
        .btn[hidden], .panel[hidden] { display: none !important; }
        .btn svg { width: 15px; height: 15px; flex: none; }
        .btn span { font-weight: 600; letter-spacing: .2px; }
        .panel {
          position: fixed; display: block; width: 372px; max-width: calc(100vw - 20px);
          background: #fff; color: #111; border: 1px solid rgba(0,0,0,.13);
          border-radius: 12px; box-shadow: 0 16px 48px rgba(0,0,0,.24); overflow: hidden;
        }
        .head {
          display: flex; align-items: center; gap: 6px; padding: 10px 12px 0;
          font-size: 12px; color: #6b6b70;
        }
        .head svg { width: 14px; height: 14px; color: #111; flex: none; }
        .head b { color: #111; font-weight: 600; }
        .head .to { margin-left: auto; }
        .head select {
          font: inherit; font-size: 12px; color: #111; background: #fff;
          border: 1px solid rgba(0,0,0,.14); border-radius: 6px; padding: 2px 4px;
          max-width: 150px; outline: none;
        }
        .head select:focus { border-color: #111; }
        .quote {
          margin: 8px 12px 0; padding: 7px 9px; border-radius: 7px;
          background: #f6f6f8; color: #55555a; font-size: 12px; line-height: 1.45;
          max-height: 60px; overflow: hidden; white-space: pre-wrap; word-break: break-word;
          -webkit-mask-image: linear-gradient(180deg, #000 65%, transparent);
                  mask-image: linear-gradient(180deg, #000 65%, transparent);
        }
        textarea {
          display: block; width: calc(100% - 24px); margin: 10px 12px 0; padding: 8px 9px;
          border: 1px solid rgba(0,0,0,.14); border-radius: 8px; resize: none;
          font: 13px/1.55 inherit; color: #111; background: #fff; outline: none;
          min-height: 62px; max-height: 160px;
        }
        textarea:focus { border-color: #111; }
        .keys {
          padding: 6px 12px 0; font-size: 11px; color: #9a9aa0;
          display: flex; align-items: center; gap: 4px;
        }
        .keys kbd {
          font: inherit; font-size: 10.5px; color: #55555a;
          background: #f2f2f4; border: 1px solid rgba(0,0,0,.08);
          border-radius: 4px; padding: 0 4px;
        }
        .keys .sep { margin: 0 2px; color: #c7c7cc; }
        .foot {
          display: flex; align-items: center; gap: 8px; padding: 8px 12px 11px;
        }
        .status {
          font-size: 11.5px; color: #86868b; flex: 1; min-width: 0;
          overflow-wrap: anywhere;
        }
        .status.err { color: #c0362c; }
        button.act {
          font: inherit; font-size: 12px; padding: 5px 12px; border-radius: 7px;
          border: 1px solid rgba(0,0,0,.14); background: #fff; color: #111; cursor: pointer;
          flex: none;
        }
        button.act.primary { background: #111; border-color: #111; color: #fff; }
        button.act.primary[disabled] { opacity: .45; cursor: default; }
        button.act:not(.primary):hover { background: #f2f2f4; }
        .toast {
          position: fixed; left: 50%; bottom: 28px; transform: translateX(-50%);
          max-width: min(440px, calc(100vw - 24px));
          padding: 8px 14px; border-radius: 999px;
          background: #111; color: #fff; pointer-events: none;
          font: 13px/1.4 -apple-system, "PingFang SC", "Helvetica Neue", system-ui, sans-serif;
          box-shadow: 0 8px 24px rgba(0,0,0,.28);
          white-space: nowrap; overflow: hidden; text-overflow: ellipsis;
        }
        .toast.err { background: #c0362c; }
        .toast.warn { background: #8a5a00; }
        .toast[hidden] { display: none !important; }
      </style>
      <div class="btn" hidden>${ICON}<span>Orca</span></div>
      <div class="toast" hidden></div>
      <div class="panel" hidden>
        <div class="head">${ICON}<b>Orca</b><span class="to">发给</span><select class="bot" title="发给哪个 bot"></select></div>
        <div class="quote"></div>
        <textarea rows="3"></textarea>
        <div class="keys"><kbd>Enter</kbd> 发入口会话<span class="sep">·</span><kbd>${NEW_KEY}</kbd> 新会话</div>
        <div class="foot">
          <div class="status"></div>
          <button class="act" data-cancel>取消</button>
          <button class="act primary" data-send>发送</button>
        </div>
      </div>
    `;
    document.documentElement.appendChild(root);

    btn = shadow.querySelector(".btn");
    panel = shadow.querySelector(".panel");
    ta = shadow.querySelector("textarea");
    ta.placeholder = `要对这段内容做什么？（Enter 发送，${NEW_KEY} 新会话）`;
    statusEl = shadow.querySelector(".status");
    selectEl = shadow.querySelector("select.bot");
    quoteEl = shadow.querySelector(".quote");
    sendBtn = shadow.querySelector("[data-send]");
    toastEl = shadow.querySelector(".toast");

    btn.addEventListener("mousedown", (e) => e.preventDefault());
    btn.addEventListener("click", showPanel);
    shadow.querySelector("[data-cancel]").addEventListener("click", hidePanel);
    sendBtn.addEventListener("click", () => submit("entry"));
    selectEl.addEventListener("change", () => {
      currentBot = selectEl.value || "";
      chrome.storage.sync.set({ bot: currentBot });
    });
    ta.addEventListener("keydown", (e) => {
      // 中文输入法选词时按回车是确认拼音，不是发送。
      if (e.isComposing || e.keyCode === 229) return;
      const intent = core.enterIntent({
        key: e.key,
        shiftKey: e.shiftKey,
        metaKey: e.metaKey,
        ctrlKey: e.ctrlKey,
        altKey: e.altKey,
        isMac,
      });
      if (intent) {
        e.preventDefault();
        submit(intent);
        return;
      }
      if (e.key === "Escape") {
        e.preventDefault();
        hidePanel();
      }
    });

    fillBotOptions([currentBot]);
  }

  function ensure() {
    if (!root || !document.documentElement.contains(root)) build();
  }

  function editable(node) {
    let el = node && (node.nodeType === 1 ? node : node.parentElement);
    while (el) {
      const tag = el.tagName;
      if (tag === "INPUT" || tag === "TEXTAREA" || el.isContentEditable) return true;
      el = el.parentElement;
    }
    return false;
  }

  function selectionInfo() {
    const sel = window.getSelection();
    if (!sel || sel.rangeCount === 0 || sel.isCollapsed) return null;
    const text = sel.toString().replace(/\u00a0/g, " ").trim();
    if (!text) return null;
    const anchor = sel.anchorNode;
    if (anchor && root && root.contains(anchor)) return null;
    if (editable(anchor)) return null;
    const rect = sel.getRangeAt(0).getBoundingClientRect();
    if (!rect || (rect.width === 0 && rect.height === 0)) return null;
    return { text, rect };
  }

  function place(el, rect) {
    const pad = 8;
    const w = el.offsetWidth;
    const h = el.offsetHeight;
    const left = Math.min(Math.max(rect.left, pad), window.innerWidth - w - pad);
    let top = rect.bottom + pad;
    if (top + h > window.innerHeight - pad) top = Math.max(pad, rect.top - h - pad);
    el.style.left = `${Math.max(pad, left)}px`;
    el.style.top = `${Math.max(pad, top)}px`;
  }

  function showButton(info) {
    ensure();
    selText = info.text;
    selRect = info.rect;
    btn.hidden = false;
    btn.style.left = `${Math.min(info.rect.right + 6, window.innerWidth - 90)}px`;
    btn.style.top = `${Math.max(4, info.rect.top - 32)}px`;
  }

  function hideButton() {
    if (btn) btn.hidden = true;
  }

  function fillBotOptions(names, emptyMeansNoBots = false) {
    if (!selectEl) return;
    const list = [];
    for (const name of names || []) {
      const clean = String(name || "").trim();
      if (clean && !list.includes(clean)) list.push(clean);
    }
    if (!list.length) {
      const option = document.createElement("option");
      option.value = "";
      option.textContent = emptyMeansNoBots ? "无可用 Bot" : "默认 Bot";
      option.selected = true;
      selectEl.textContent = "";
      selectEl.appendChild(option);
      return;
    }
    // 没有明确选过 Bot 时保留空值选项，提交后由桥按共享规则动态解析默认 Bot。
    if (!currentBot || !list.includes(currentBot)) {
      list.unshift("");
      if (currentBot && !list.includes(currentBot)) currentBot = "";
    }
    selectEl.textContent = "";
    for (const name of list) {
      const option = document.createElement("option");
      option.value = name;
      option.textContent = name || "默认 Bot";
      if (name === currentBot) option.selected = true;
      selectEl.appendChild(option);
    }
  }

  function applyBotList(names) {
    const reconciled = core.reconcileBotSelection({ bots: names, currentBot });
    currentBot = reconciled.currentBot;
    noBots = reconciled.noBots;
    botsReady = true;
    if (reconciled.clearStoredBot) chrome.storage.sync.set({ bot: "" });
    fillBotOptions(reconciled.bots, noBots);
    render();
  }

  function ensureBots() {
    const seq = ++botsRequestSeq;
    botsReady = false;
    render();
    chrome.runtime.sendMessage({ type: "bots" }, (res) => {
      if (seq !== botsRequestSeq) return;
      const lastError = chrome.runtime.lastError && chrome.runtime.lastError.message;
      const parsed = core.parseBotsResult(res, lastError);
      if (parsed.ok) {
        applyBotList(parsed.bots);
      } else {
        botsReady = true;
        render();
      }
    });
  }

  function render() {
    if (!panel) return;
    panel.hidden = !ui.open;
    sendBtn.disabled = ui.disabled || !botsReady || noBots;
    if (selectEl) selectEl.disabled = !botsReady || noBots;
    let statusText = ui.status || "";
    let statusKind = ui.statusKind || "";
    if (!statusText && noBots) {
      statusText = "没有可用的 Bot，请先在 Orca 创建或启用 Bot";
      statusKind = "err";
    }
    statusEl.textContent = statusText;
    statusEl.className = "status" + (statusKind === "err" ? " err" : "");
  }

  function showPanel() {
    if (!selText || !selRect) return;
    isOpen = true;
    hideButton();
    ui = core.step(ui, { type: "open" }).state;
    quoteEl.textContent = selText.length > 400 ? `${selText.slice(0, 400)}…` : selText;
    ta.value = "";
    panel.hidden = false;
    render();
    place(panel, selRect);
    ensureBots();
    ta.focus();
  }

  // 失败收起时不清草稿：只有成功 / 已入队才真正关掉面板。
  // 发送中（ui.disabled）状态机直接拒绝 close：滚动、点外面、Esc、取消都不清草稿。
  function hidePanel() {
    ui = core.step(ui, { type: "close" }).state;
    isOpen = ui.open;
    if (panel) panel.hidden = !ui.open;
    if (!ui.open && ta) ta.value = "";
    render();
  }

  function showToast(text, kind) {
    ensure();
    toastEl.className = `toast${kind === "err" ? " err" : kind === "warn" ? " warn" : ""}`;
    toastEl.textContent = text;
    toastEl.hidden = false;
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => {
      toastEl.hidden = true;
    }, kind === "ok" ? 1600 : 4500);
  }

  function submit(mode) {
    if (!selText || ui.disabled || !botsReady || noBots) return;
    const instruction = core.normalizeDraft(ta.value);
    ui = core.step(ui, { type: "submit", draft: instruction }).state;
    render();

    const request = core.buildSendRequest({
      bot: (selectEl && selectEl.value) || currentBot || "",
      mode,
      text: selText,
      title: document.title,
      url: location.href,
      sourceApp: "Chrome",
      instruction,
    });

    chrome.runtime.sendMessage(request, (res) => {
      const lastError = chrome.runtime.lastError && chrome.runtime.lastError.message;
      const result = core.parseSendResult(res, lastError);
      const next = core.step(ui, { type: "result", result });
      ui = next.state;
      for (const effect of next.effects) {
        if (effect.type === "toast") showToast(effect.text, effect.kind);
      }
      if (!ui.open) {
        hidePanel();
      } else {
        render();
        // 失败弹回时把草稿回填进输入框：状态机一直保留着 ui.draft。
        if (ta) ta.value = ui.draft;
      }
    });
  }

  let timer = null;
  function scheduleCheck() {
    clearTimeout(timer);
    timer = setTimeout(() => {
      if (isOpen) return;
      const info = selectionInfo();
      if (info) showButton(info);
      else hideButton();
    }, 10);
  }

  chrome.storage.sync.get({ bot: "" }, (cfg) => {
    currentBot = (cfg && cfg.bot) || "";
    if (selectEl) fillBotOptions(currentBot ? [currentBot] : []);
  });

  document.addEventListener("mouseup", scheduleCheck, true);
  document.addEventListener("keyup", (e) => {
    if (e.key === "Escape" && isOpen) {
      hidePanel();
      return;
    }
    if (e.shiftKey || e.key.startsWith("Arrow")) scheduleCheck();
  }, true);
  document.addEventListener("mousedown", (e) => {
    if (root && e.composedPath().includes(root)) return;
    if (isOpen) hidePanel();
    else hideButton();
  }, true);
  window.addEventListener("scroll", () => {
    if (isOpen) hidePanel();
    else hideButton();
  }, true);
  window.addEventListener("resize", () => {
    if (isOpen) hidePanel();
    else hideButton();
  });
})();
