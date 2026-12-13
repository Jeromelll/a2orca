const HOST = "com.onorca.select";

chrome.runtime.onMessage.addListener((msg, _sender, sendResponse) => {
  if (!msg || msg.type !== "ask") return;
  chrome.storage.sync.get({ bot: "主" }, (cfg) => {
    chrome.runtime.sendNativeMessage(
      HOST,
      { subject: msg.subject, body: msg.body, bot: cfg.bot || "主" },
      (res) => {
        if (chrome.runtime.lastError) {
          sendResponse({
            ok: false,
            error: `${chrome.runtime.lastError.message}（本地桥没装好？）`,
          });
          return;
        }
        sendResponse(res || { ok: false, error: "本地桥没有返回" });
      }
    );
  });
  return true;
});
