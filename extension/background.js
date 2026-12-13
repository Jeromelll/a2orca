const HOST = "com.onorca.select";

function askBridge(payload, sendResponse) {
  chrome.runtime.sendNativeMessage(HOST, payload, (res) => {
    if (chrome.runtime.lastError) {
      sendResponse({ ok: false, error: chrome.runtime.lastError.message });
      return;
    }
    sendResponse(res || { ok: false, error: "本地桥没有返回" });
  });
}

chrome.runtime.onMessage.addListener((msg, _sender, sendResponse) => {
  if (!msg || (msg.type !== "ask" && msg.type !== "bots")) return;
  if (msg.type === "bots") {
    askBridge({ type: "bots" }, sendResponse);
    return true;
  }
  askBridge(
    {
      type: "ask",
      bot: msg.bot || "主",
      mode: msg.mode === "new" ? "new" : "entry",
      subject: msg.subject,
      body: msg.body,
      text: msg.text,
      title: msg.title,
      url: msg.url,
      sourceApp: msg.sourceApp,
      files: msg.files,
      instruction: msg.instruction,
    },
    sendResponse
  );
  return true;
});
