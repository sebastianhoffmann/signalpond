const statusRefreshIntervalMs = 5_000;
let statusRefreshTimer = null;
let statusRefreshActive = false;

function stopStatusPolling() {
  if (statusRefreshTimer !== null) window.clearInterval(statusRefreshTimer);
  statusRefreshTimer = null;
}

async function refreshStatus(openAfterLoad = false) {
  if (statusRefreshActive) return;
  const slot = document.querySelector("#status-modal-slot");
  if (!slot) return;

  statusRefreshActive = true;
  try {
    const current = slot.querySelector("#status-dialog");
    const keepOpen = openAfterLoad || (current?.open ?? false);
    const scrollTop = current?.scrollTop ?? 0;
    const response = await fetch("/partials/status", {
      headers: { Accept: "text/html" },
      cache: "no-store",
    });
    if (!response.ok) return;

    slot.innerHTML = await response.text();
    const replacement = slot.querySelector("#status-dialog");
    if (keepOpen && replacement) {
      replacement.showModal();
      replacement.scrollTop = scrollTop;
      replacement.addEventListener("close", stopStatusPolling, { once: true });
    }
  } catch {
    // Leave the currently displayed status intact when a refresh fails.
  } finally {
    statusRefreshActive = false;
  }
}

async function openStatus() {
  await refreshStatus(true);
  if (document.querySelector("#status-dialog")?.open && statusRefreshTimer === null) {
    statusRefreshTimer = window.setInterval(refreshStatus, statusRefreshIntervalMs);
  }
}

document.addEventListener("click", (event) => {
  const target = event.target instanceof Element ? event.target : null;
  if (target?.closest("[data-status-open]")) openStatus();
});
