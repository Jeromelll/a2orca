const botInput = document.getElementById("bot");
const msg = document.getElementById("msg");
document.getElementById("eid").textContent = chrome.runtime.id;

chrome.storage.sync.get({ bot: "" }, (cfg) => {
  botInput.value = cfg.bot;
});

document.getElementById("save").addEventListener("click", () => {
  const bot = botInput.value.trim();
  chrome.storage.sync.set({ bot }, () => {
    msg.textContent = `已保存：${bot || "默认 Bot"}`;
    setTimeout(() => (msg.textContent = ""), 1500);
  });
});
