browser.action.onClicked.addListener(async (tab) => {
  if (!tab.url) return;
  try {
    await browser.runtime.sendNativeMessage({ type: "download", url: tab.url });
  } catch (e) {
    console.error("VideoGrab native message failed", e);
  }
});
