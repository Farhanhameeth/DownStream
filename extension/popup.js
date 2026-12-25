const list = document.getElementById("list"), takeOver = document.getElementById("takeOver");

function note(text) {
  const p = document.createElement("p");
  p.className = "note"; p.textContent = text;
  list.replaceChildren(p);
}

chrome.storage.local.get("takeOver").then((s) => { takeOver.checked = !!s.takeOver; });
takeOver.addEventListener("change", () => chrome.storage.local.set({ takeOver: takeOver.checked }));

(async () => {
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  const r = await chrome.runtime.sendMessage({ type: "choices", tabId: tab.id });
  if (!r.ok) return note(r.error);
  if (!r.value.length) return note("Nothing found yet. Play the video, then open this again.");
  list.replaceChildren(...r.value.map((choice) => {
    const b = document.createElement("button"), label = document.createElement("b"), detail = document.createElement("span");
    b.disabled = !!choice.disabled;
    label.textContent = choice.label; detail.textContent = choice.detail || "";
    b.append(label, detail);
    b.addEventListener("click", async () => {
      b.disabled = true;
      const sent = await chrome.runtime.sendMessage({ type: "download", choice });
      detail.textContent = sent.ok ? "Downloading in Downstream" : sent.error;
      if (!sent.ok) b.disabled = false;
    });
    return b;
  }));
})();
