// The selftest reads this flag through CDP to prove the worker ran and has extension storage.
chrome.runtime.onInstalled.addListener(() => {
  chrome.storage.local.set({ installed: true });
});
