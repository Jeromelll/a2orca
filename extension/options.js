const botInput = document.getElementById("bot");
const msg = document.getElementById("msg");
document.getElementById("eid").textContent = chrome.runtime.id;

chrome.storage.sync.get({ bot: "主" }, (cfg) => {
  botInput.value = cfg.bot;
});

document.getElementById("save").addEventListener("click", () => {
  const bot = botInput.value.trim() || "主";
  chrome.storage.sync.set({ bot }, () => {
    msg.textContent = `已保存：${bot}`;
    setTimeout(() => (msg.textContent = ""), 1500);
  });
});
