(() => {
  if (window.__orcaSelectLoaded) return;
  window.__orcaSelectLoaded = true;

  const MAX_SELECTION = 12000;
  let root, shadow, btn, panel, ta, statusEl, nameEl, quoteEl, sendBtn, toastEl;
  let selText = "";
  let selRect = null;
  let isOpen = false;
  let toastTimer = null;
  let sendSeq = 0;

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
        .head .host { margin-left: auto; max-width: 170px; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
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
        .foot {
          display: flex; align-items: center; gap: 8px; padding: 8px 12px 11px;
        }
        .status { font-size: 11.5px; color: #86868b; flex: 1; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
        .status.err { color: #c0362c; }
        button.act {
          font: inherit; font-size: 12px; padding: 5px 12px; border-radius: 7px;
          border: 1px solid rgba(0,0,0,.14); background: #fff; color: #111; cursor: pointer;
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
        .toast[hidden] { display: none !important; }
      </style>
      <div class="btn" hidden>${ICON}<span>Orca</span></div>
      <div class="toast" hidden></div>
      <div class="panel" hidden>
        <div class="head">${ICON}<b>Orca</b><span class="host"></span></div>
        <div class="quote"></div>
        <textarea placeholder="要对这段内容做什么？（Enter 发送）" rows="3"></textarea>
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
    statusEl = shadow.querySelector(".status");
    nameEl = shadow.querySelector(".head .host");
    quoteEl = shadow.querySelector(".quote");
    sendBtn = shadow.querySelector("[data-send]");
    toastEl = shadow.querySelector(".toast");

    btn.addEventListener("mousedown", (e) => e.preventDefault());
    btn.addEventListener("click", openPanel);
    shadow.querySelector("[data-cancel]").addEventListener("click", close);
    sendBtn.addEventListener("click", submit);
    ta.addEventListener("keydown", (e) => {
      if (e.key === "Enter" && !e.shiftKey) {
        e.preventDefault();
        submit();
      }
      if (e.key === "Escape") {
        e.preventDefault();
        close();
      }
    });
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
    let left = Math.min(Math.max(rect.left, pad), window.innerWidth - w - pad);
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

  function openPanel() {
    if (!selText || !selRect) return;
    isOpen = true;
    hideButton();
    nameEl.textContent = location.hostname;
    quoteEl.textContent = selText.length > 400 ? selText.slice(0, 400) + "…" : selText;
    statusEl.textContent = "";
    statusEl.classList.remove("err");
    ta.value = "";
    sendBtn.disabled = false;
    panel.hidden = false;
    place(panel, selRect);
    ta.focus();
  }

  function close() {
    isOpen = false;
    if (panel) panel.hidden = true;
    if (ta) ta.value = "";
  }

  function compose(instruction) {
    const lines = selText.split(/\r?\n/);
    const quoted = lines.map((l) => "> " + l).join("\n");
    return [
      `来源：${document.title || location.hostname}`,
      `URL：${location.href}`,
      "",
      "选中内容：",
      quoted,
      "",
      `指令：${instruction || "请处理这段内容。"}`,
    ].join("\n");
  }

  function showToast(text, kind) {
    ensure();
    toastEl.className = "toast" + (kind === "err" ? " err" : "");
    toastEl.textContent = text;
    toastEl.hidden = false;
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => {
      toastEl.hidden = true;
    }, kind === "err" ? 4500 : 1600);
  }

  function submit() {
    if (!selText || sendBtn.disabled) return;
    sendBtn.disabled = true;
    const instruction = ta.value.trim();
    const body = compose(instruction);
    const subject = `[划词] ${document.title || location.hostname}`.slice(0, 90);
    const seq = ++sendSeq;
    close();
    showToast("已发送");
    chrome.runtime.sendMessage({ type: "ask", subject, body }, (res) => {
      const err =
        (chrome.runtime.lastError && chrome.runtime.lastError.message) ||
        (res && res.error) ||
        (!res || !res.ok ? "无法连接 Orca" : "");
      if (!err) return;
      showToast(seq === sendSeq ? `没送出去：${err}` : `上一条没送出去：${err}`, "err");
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

  document.addEventListener("mouseup", scheduleCheck, true);
  document.addEventListener("keyup", (e) => {
    if (e.key === "Escape" && isOpen) {
      close();
      return;
    }
    if (e.shiftKey || e.key.startsWith("Arrow")) scheduleCheck();
  }, true);
  document.addEventListener("mousedown", (e) => {
    if (root && e.composedPath().includes(root)) return;
    if (isOpen) close();
    else hideButton();
  }, true);
  window.addEventListener("scroll", () => {
    if (isOpen) close();
    else hideButton();
  }, true);
  window.addEventListener("resize", () => {
    if (isOpen) close();
    else hideButton();
  });
})();
