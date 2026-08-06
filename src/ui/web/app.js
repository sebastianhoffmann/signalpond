const statusRefreshIntervalMs = 5_000;
let statusRefreshTimer = null;
let statusRefreshActive = false;
let oidcSessionExpired = false;
let oidcPopup = null;
let activeLiveUpdateTarget = null;

class OidcSessionExpiredError extends Error {}

function setOidcSessionExpired() {
  oidcSessionExpired = true;
  if (activeLiveUpdateTarget) updateLiveControl(activeLiveUpdateTarget);
}

async function authenticatedFetch(input, init) {
  const response = await fetch(input, init);
  if (response.status === 401) {
    setOidcSessionExpired();
    throw new OidcSessionExpiredError();
  }
  return response;
}

function openOidcSignIn() {
  if (oidcPopup && !oidcPopup.closed) {
    oidcPopup.focus();
    return;
  }
  oidcPopup = window.open(
    "/auth/oidc/reauthenticate",
    "signalpond-oidc-reauthenticate",
    "popup,width=720,height=760",
  );
}

function completeOidcSignIn() {
  if (!oidcSessionExpired) return;
  oidcSessionExpired = false;
  oidcPopup = null;
  if (!activeLiveUpdateTarget) return;
  setLiveUpdateError(activeLiveUpdateTarget, false);
  updateLiveControl(activeLiveUpdateTarget);
  pollLiveUpdates(activeLiveUpdateTarget);
}

window.addEventListener("message", (event) => {
  if (event.origin === window.location.origin && event.data === "signalpond:oidc-reauthenticated") {
    completeOidcSignIn();
  }
});

if (typeof BroadcastChannel === "function") {
  const oidcChannel = new BroadcastChannel("signalpond-oidc");
  oidcChannel.addEventListener("message", (event) => {
    if (event.data === "reauthenticated") completeOidcSignIn();
  });
}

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
    const response = await authenticatedFetch("/partials/status", {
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

function arrangeTraceTree(dialog) {
  const rootContainer = dialog.querySelector("[data-trace-roots]");
  const unattachedSection = dialog.querySelector("[data-trace-unattached]");
  const unattachedContainer = dialog.querySelector("[data-trace-unattached-spans]");
  if (!rootContainer || !unattachedSection || !unattachedContainer) return;

  const spans = [...rootContainer.querySelectorAll("[data-trace-span]")];
  const byId = new Map();
  for (const span of spans) {
    if (!byId.has(span.dataset.spanId)) byId.set(span.dataset.spanId, span);
  }

  const children = new Map();
  const roots = [];
  const unattached = [];
  for (const span of spans) {
    const parentId = span.dataset.parentSpanId ?? "";
    if (/^0+$/.test(parentId)) {
      roots.push(span);
    } else if (byId.has(parentId)) {
      const siblings = children.get(parentId) ?? [];
      siblings.push(span);
      children.set(parentId, siblings);
    } else {
      unattached.push(span);
    }
  }

  const byStartTime = (left, right) => {
    const a = BigInt(left.dataset.start || "0");
    const b = BigInt(right.dataset.start || "0");
    return a < b ? -1 : a > b ? 1 : 0;
  };
  roots.sort(byStartTime);
  unattached.sort(byStartTime);
  for (const siblings of children.values()) siblings.sort(byStartTime);

  const starts = spans.map((span) => BigInt(span.dataset.start || "0"));
  const ends = spans.map((span) => BigInt(span.dataset.end || span.dataset.start || "0"));
  const traceStart = starts.reduce((lowest, value) => value < lowest ? value : lowest, starts[0] ?? 0n);
  const traceEnd = ends.reduce((highest, value) => value > highest ? value : highest, ends[0] ?? traceStart);
  const traceDuration = traceEnd > traceStart ? traceEnd - traceStart : 1n;
  for (const span of spans) {
    const start = BigInt(span.dataset.start || "0");
    const rawEnd = BigInt(span.dataset.end || span.dataset.start || "0");
    const end = rawEnd > start ? rawEnd : start;
    const left = Number((start - traceStart) * 10_000n / traceDuration) / 100;
    const width = Math.max(0.15, Number((end - start) * 10_000n / traceDuration) / 100);
    const bar = span.querySelector("[data-waterfall-bar]");
    if (bar) {
      bar.style.left = `${Math.max(0, left)}%`;
      bar.style.width = `${Math.min(100 - Math.max(0, left), width)}%`;
    }
  }

  rootContainer.replaceChildren();
  unattachedContainer.replaceChildren();
  const placed = new Set();
  const place = (span, container, depth) => {
    if (placed.has(span)) return;
    placed.add(span);
    span.style.setProperty("--span-depth", String(depth));
    container.append(span);
    for (const child of children.get(span.dataset.spanId) ?? []) place(child, container, depth + 1);
  };
  for (const root of roots) place(root, rootContainer, 0);
  for (const span of unattached) place(span, unattachedContainer, 0);
  for (const span of spans) {
    if (!placed.has(span)) place(span, unattachedContainer, 0);
  }
  unattachedSection.hidden = unattachedContainer.childElementCount === 0;
}

function formatTimestamp(element) {
  try {
    const nanoseconds = BigInt(element.dataset.unixNano || "0");
    const milliseconds = nanoseconds / 1_000_000n;
    const date = new Date(Number(milliseconds));
    if (!Number.isFinite(date.getTime())) return;
    const part = element.dataset.timestampPart;
    const options = part === "time"
      ? {
          hour: "2-digit",
          minute: "2-digit",
          second: "2-digit",
          fractionalSecondDigits: 3,
        }
      : part === "date"
        ? {
            year: "numeric",
            month: "short",
            day: "2-digit",
          }
        : {
            year: "numeric",
            month: "short",
            day: "2-digit",
            hour: "2-digit",
            minute: "2-digit",
            second: "2-digit",
            fractionalSecondDigits: 3,
          };
    element.textContent = new Intl.DateTimeFormat(undefined, options).format(date);
    const fraction = (nanoseconds % 1_000_000_000n).toString().padStart(9, "0");
    element.title = date.toISOString().replace(/\.\d{3}Z$/, `.${fraction}Z`);
  } catch {
    // Keep the raw nanosecond value when the browser cannot format it.
  }
}

function formatTimestamps(root = document) {
  for (const element of root.querySelectorAll("time[data-unix-nano]")) formatTimestamp(element);
}

function decorateTelemetry(root = document) {
  for (const link of root.querySelectorAll("[data-correlation-trace]")) {
    if (!/^0+$/.test(link.dataset.traceId ?? "")) continue;
    link.removeAttribute("data-trace-open");
    link.setAttribute("aria-disabled", "true");
    if (link instanceof HTMLButtonElement) link.disabled = true;
    link.classList.remove("text-sky-300", "hover:text-sky-200", "hover:underline");
    link.classList.add("text-slate-400");
  }
  for (const section of root.querySelectorAll("[data-special-section]")) {
    const required = [...section.querySelectorAll("[data-special-required]")];
    const values = required.length > 0
      ? required
      : [...section.querySelectorAll("[data-special-value]")];
    const populated = values
      .some((value) => value.textContent.trim() !== "");
    section.hidden = !populated;
  }
  for (const status of root.querySelectorAll("[data-span-status]")) {
    const value = status.dataset.spanStatus;
    if (value === "Error") {
      status.textContent = "⚠ Error";
      status.classList.add("text-red-400");
    } else if (value === "OK") {
      status.textContent = "✓ OK";
      status.classList.add("text-emerald-400");
    } else {
      status.hidden = true;
    }
  }
  for (const status of root.querySelectorAll("[data-http-status]")) {
    const code = Number(status.dataset.httpStatus);
    if (!code) {
      status.hidden = true;
    } else if (code >= 400) {
      status.textContent = `⚠ ${code}`;
      status.classList.add("text-red-400");
    } else {
      status.textContent = String(code);
      status.classList.add("text-emerald-400");
    }
  }
}

async function loadRelatedLogs(traceId, dialog) {
  const container = dialog.querySelector("[data-trace-related-logs]");
  if (!container) return;
  try {
    const response = await authenticatedFetch(`/partials/traces/${encodeURIComponent(traceId)}/logs`, {
      headers: { Accept: "text/html" },
      cache: "no-store",
    });
    if (!response.ok) throw new Error("request failed");
    const html = await response.text();
    if (html.trim() === "") {
      return;
    }
    container.innerHTML = html;
    const section = container.closest("[data-trace-related-logs-section]");
    if (section) section.hidden = false;
    formatTimestamps(container);
    decorateTelemetry(container);
  } catch {
    container.innerHTML = '<p class="text-sm text-red-400">Related logs could not be loaded.</p>';
  }
}

const liveUpdateIntervalMs = 3_000;
const liveUpdateErrorIntervalMs = 10_000;
const liveScrollThresholdPx = 8;
let liveUpdateInFlight = false;
let signalFilters = null;

function signalListItems(list) {
  return [...list.children].filter((item) => item instanceof HTMLElement && item.dataset.resourceId !== undefined);
}

function signalItemResourceName(item) {
  return item.querySelector("[data-resource-open]")?.textContent.trim() || "Unknown resource";
}

function applySignalFilters() {
  if (!signalFilters) return;
  const resourceName = signalFilters.resource.value;
  const query = signalFilters.text.value.trim().toLocaleLowerCase();
  for (const item of signalListItems(signalFilters.list)) {
    const searchable = item.querySelector("[data-filter-text]")?.textContent ?? "";
    const key = item.dataset.seriesKey ?? "";
    const resourceMatches = resourceName === "" || signalItemResourceName(item) === resourceName;
    const textMatches = query === "" || `${searchable}\n${key}`.toLocaleLowerCase().includes(query);
    item.hidden = !(resourceMatches && textMatches);
  }
}

function refreshSignalFilterResources() {
  if (!signalFilters) return;
  const previous = signalFilters.resource.value;
  const resources = new Map();
  for (const item of signalListItems(signalFilters.list)) {
    const name = signalItemResourceName(item);
    if (!resources.has(name)) resources.set(name, name);
  }

  const options = [...resources]
    .sort((left, right) => left[1].localeCompare(right[1], undefined, { sensitivity: "base" }))
    .map(([name, label]) => {
      const option = document.createElement("option");
      option.value = name;
      option.textContent = label;
      return option;
    });
  signalFilters.resource.replaceChildren(new Option("All", ""), ...options);
  if (resources.has(previous)) signalFilters.resource.value = previous;
  applySignalFilters();
}

function initializeSignalFilters() {
  const controls = document.querySelector("[data-signal-filters]");
  const listId = controls?.dataset.listId;
  const list = listId ? document.getElementById(listId) : null;
  const resource = controls?.querySelector("[data-resource-filter]");
  const text = controls?.querySelector("[data-text-filter]");
  if (!list || !(resource instanceof HTMLSelectElement) || !(text instanceof HTMLInputElement)) return;

  signalFilters = { list, resource, text };
  resource.addEventListener("change", applySignalFilters);
  text.addEventListener("input", applySignalFilters);
  refreshSignalFilterResources();
}

function parseSequence(value) {
  try {
    return BigInt(value || "0");
  } catch {
    return 0n;
  }
}

function newestRenderedSequence(list) {
  let newest = 0n;
  for (const item of list.querySelectorAll("[data-sequence]")) {
    const sequence = parseSequence(item.dataset.sequence);
    if (sequence > newest) newest = sequence;
  }
  return newest;
}

function pruneEvictedItems(list, oldest) {
  if (oldest === 0n) return;
  for (const item of list.querySelectorAll("[data-sequence]")) {
    if (parseSequence(item.dataset.sequence) < oldest) item.remove();
  }
}

function tableRows(html) {
  const body = document.createElement("tbody");
  body.innerHTML = html;
  return [...body.children];
}

function fragmentElements(html) {
  const template = document.createElement("template");
  template.innerHTML = html;
  return [...template.content.children];
}

function highlightLiveItem(item, kind) {
  const className = kind === "updated" ? "live-updated" : "live-added";
  item.classList.add(className);
  window.setTimeout(() => item.classList.remove(className), kind === "updated" ? 1_200 : 1_600);
}

function applyLiveUpdate(signal, list, html, oldest) {
  if (html.trim() !== "") {
    if (signal === "logs") {
      const items = fragmentElements(html);
      list.prepend(...items);
      for (const item of items) highlightLiveItem(item, "added");
    } else if (signal === "traces") {
      const rows = tableRows(html);
      list.prepend(...rows);
      for (const row of rows) highlightLiveItem(row, "added");
    } else {
      for (const row of tableRows(html)) {
        const slot = row.dataset.seriesSlot;
        const existing = slot === undefined ? null : list.querySelector(`[data-series-slot="${slot}"]`);
        if (existing) {
          const kind = existing.dataset.seriesKey === row.dataset.seriesKey ? "updated" : "added";
          existing.replaceWith(row);
          highlightLiveItem(row, kind);
        } else {
          list.append(row);
          highlightLiveItem(row, "added");
        }
      }
    }
  }
  pruneEvictedItems(list, oldest);
  formatTimestamps(list);
  decorateTelemetry(list);
  refreshSignalFilterResources();
}

function liveUpdateTarget() {
  const candidates = [
    ["logs", document.querySelector("#log-list")],
    ["traces", document.querySelector("#trace-list")],
    ["metrics", document.querySelector("#metric-list")],
  ];
  for (const [signal, list] of candidates) if (list) return {
    signal,
    list,
    cursor: newestRenderedSequence(list),
    button: document.querySelector("[data-live-toggle]"),
    manualPaused: false,
    automaticPaused: false,
    automaticScrollPause: signal === "logs" || signal === "traces",
    scrollReferenceY: window.scrollY,
    ignoreScroll: false,
    error: false,
    pollTimer: null,
  };
  return null;
}

function liveUpdatesPaused(target) {
  return oidcSessionExpired || target.manualPaused || target.automaticPaused;
}

function updateLiveControl(target) {
  const button = target.button;
  if (!(button instanceof HTMLButtonElement)) return;
  const paused = liveUpdatesPaused(target);
  const label = button.querySelector("[data-live-label]");
  const error = button.querySelector("[data-live-error]");
  if (oidcSessionExpired) {
    if (label) label.textContent = "Session expired. Sign in";
    if (error instanceof HTMLElement) error.hidden = true;
    button.setAttribute("aria-pressed", "false");
    button.title = "Open sign-in window";
    return;
  }
  if (label) label.textContent = paused ? "Resume" : "Pause";
  if (error instanceof HTMLElement) error.hidden = !target.error;
  button.setAttribute("aria-pressed", String(paused));
  button.title = target.manualPaused
    ? "Live updates manually paused"
    : target.automaticPaused
      ? "Live updates paused while scrolling down"
      : target.error
        ? "Live update failed; retrying"
        : "Pause live updates";
}

function setLiveUpdateError(target, failed) {
  if (target.error === failed) return;
  target.error = failed;
  updateLiveControl(target);
}

function resumeLiveUpdates(target) {
  const wasPaused = liveUpdatesPaused(target);
  target.manualPaused = false;
  target.automaticPaused = false;
  target.scrollReferenceY = window.scrollY;
  updateLiveControl(target);
  if (wasPaused) pollLiveUpdates(target);
}

function toggleLiveUpdates(target) {
  if (liveUpdatesPaused(target)) {
    resumeLiveUpdates(target);
  } else {
    target.manualPaused = true;
    updateLiveControl(target);
  }
}

function handleLiveScroll(target) {
  if (!target.automaticScrollPause || target.ignoreScroll) return;
  const current = window.scrollY;
  const difference = current - target.scrollReferenceY;
  if (Math.abs(difference) < liveScrollThresholdPx) return;
  target.scrollReferenceY = current;
  if (target.manualPaused) return;

  if (difference > 0) {
    if (!target.automaticPaused) {
      target.automaticPaused = true;
      updateLiveControl(target);
    }
  } else if (target.automaticPaused) {
    target.automaticPaused = false;
    updateLiveControl(target);
    pollLiveUpdates(target);
  }
}

async function pollLiveUpdates(target) {
  if (liveUpdateInFlight) return;
  if (document.hidden || liveUpdatesPaused(target)) {
    scheduleLiveUpdate(target);
    return;
  }
  liveUpdateInFlight = true;
  try {
    const response = await authenticatedFetch(`/partials/${target.signal}?after=${target.cursor}`, {
      headers: { Accept: "text/html" },
      cache: "no-store",
    });
    if (!response.ok) {
      setLiveUpdateError(target, true);
      return;
    }
    const html = await response.text();
    setLiveUpdateError(target, false);
    if (liveUpdatesPaused(target)) return;
    const oldest = parseSequence(response.headers.get("X-Signalpond-Oldest-Sequence"));
    const newest = parseSequence(response.headers.get("X-Signalpond-Newest-Sequence"));
    target.ignoreScroll = true;
    applyLiveUpdate(target.signal, target.list, html, oldest);
    window.requestAnimationFrame(() => {
      target.scrollReferenceY = window.scrollY;
      target.ignoreScroll = false;
    });
    if (newest > target.cursor) target.cursor = newest;
  } catch (error) {
    setLiveUpdateError(target, true);
    if (error instanceof OidcSessionExpiredError) setOidcSessionExpired();
    updateLiveControl(target);
    // The slower error interval retries from the same sequence cursor.
  } finally {
    liveUpdateInFlight = false;
    scheduleLiveUpdate(target);
  }
}

function scheduleLiveUpdate(target) {
  if (target.pollTimer !== null) window.clearTimeout(target.pollTimer);
  const delay = target.error ? liveUpdateErrorIntervalMs : liveUpdateIntervalMs;
  target.pollTimer = window.setTimeout(() => {
    target.pollTimer = null;
    pollLiveUpdates(target);
  }, delay);
}

function startLiveUpdates() {
  const target = liveUpdateTarget();
  if (!target) return;
  activeLiveUpdateTarget = target;
  updateLiveControl(target);
  target.button?.addEventListener("click", () => {
    if (oidcSessionExpired) openOidcSignIn(); else toggleLiveUpdates(target);
  });
  if (target.automaticScrollPause) {
    window.addEventListener("scroll", () => handleLiveScroll(target), { passive: true });
  }
  pollLiveUpdates(target);
  document.addEventListener("visibilitychange", () => {
    if (!document.hidden) pollLiveUpdates(target);
  });
}

function renderMetricChart(dialog) {
  const section = dialog.querySelector("[data-metric-chart-section]");
  const container = dialog.querySelector("[data-metric-chart]");
  if (!section || !container) return;
  const points = [...dialog.querySelectorAll("[data-metric-point]")]
    .map((element) => ({
      timestamp: Number(element.dataset.timestamp),
      value: Number(element.dataset.value),
    }))
    .filter((point) => Number.isFinite(point.timestamp) && Number.isFinite(point.value))
    .reverse();
  if (points.length < 2) return;

  const width = 800;
  const height = 160;
  const padding = 12;
  const minimum = Math.min(...points.map((point) => point.value));
  const maximum = Math.max(...points.map((point) => point.value));
  const range = maximum - minimum || 1;
  const firstTime = points[0].timestamp;
  const timeRange = points.at(-1).timestamp - firstTime || 1;
  const coordinates = points.map((point) => {
    const x = padding + ((point.timestamp - firstTime) / timeRange) * (width - padding * 2);
    const y = height - padding - ((point.value - minimum) / range) * (height - padding * 2);
    return `${x},${y}`;
  }).join(" ");

  const svg = document.createElementNS("http://www.w3.org/2000/svg", "svg");
  svg.setAttribute("viewBox", `0 0 ${width} ${height}`);
  svg.setAttribute("preserveAspectRatio", "none");
  svg.setAttribute("class", "h-full w-full");
  svg.setAttribute("role", "img");
  svg.setAttribute("aria-label", `Metric values from ${minimum} to ${maximum}`);
  const line = document.createElementNS(svg.namespaceURI, "polyline");
  line.setAttribute("points", coordinates);
  line.setAttribute("fill", "none");
  line.setAttribute("stroke", "#38bdf8");
  line.setAttribute("stroke-width", "2");
  line.setAttribute("vector-effect", "non-scaling-stroke");
  svg.append(line);
  container.replaceChildren(svg);
  section.hidden = false;
}

async function openTrace(opener) {
  const traceId = opener.dataset.traceId;
  const slot = document.querySelector("#trace-modal-slot");
  if (!slot || !/^[0-9a-f]{32}$/i.test(traceId ?? "")) return;

  try {
    const response = await authenticatedFetch(`/partials/traces/${encodeURIComponent(traceId)}`, {
      headers: { Accept: "text/html" },
      cache: "no-store",
    });
    if (!response.ok) return;
    slot.innerHTML = await response.text();
    const dialog = slot.querySelector("#trace-dialog");
    if (!dialog) return;
    arrangeTraceTree(dialog);
    formatTimestamps(dialog);
    decorateTelemetry(dialog);
    dialog.showModal();
    loadRelatedLogs(traceId, dialog);
  } catch {
    // Leave the trace list usable when a detail request fails.
  }
}

async function openResource(opener) {
  const resourceId = opener.dataset.resourceId;
  const slot = document.querySelector("#resource-modal-slot");
  if (!slot || !/^(?:[1-9]|[1-9][0-9]|1[0-9]{2}|2[0-4][0-9]|25[0-5])$/.test(resourceId ?? "")) return;

  try {
    const response = await authenticatedFetch(`/partials/resources/${encodeURIComponent(resourceId)}`, {
      headers: { Accept: "text/html" },
      cache: "no-store",
    });
    if (!response.ok) return;
    slot.innerHTML = await response.text();
    const dialog = slot.querySelector("#resource-dialog");
    if (!dialog) return;
    dialog.showModal();
  } catch {
    // Keep the originating trace page or dialog usable when loading fails.
  }
}

async function openLog(opener) {
  const sequence = opener.dataset.logSequence;
  const slot = document.querySelector("#log-modal-slot");
  if (!slot || !/^[1-9][0-9]*$/.test(sequence ?? "")) return;

  try {
    const response = await authenticatedFetch(`/partials/logs/${encodeURIComponent(sequence)}`, {
      headers: { Accept: "text/html" },
      cache: "no-store",
    });
    if (!response.ok) return;
    slot.innerHTML = await response.text();
    const dialog = slot.querySelector("#log-dialog");
    if (!dialog) return;
    formatTimestamps(dialog);
    decorateTelemetry(dialog);
    dialog.showModal();
  } catch {
    // Keep the log list usable when a retained entry disappears mid-request.
  }
}

async function openScope(opener) {
  const scopeId = opener.dataset.scopeId;
  const slot = document.querySelector("#scope-modal-slot");
  if (!slot || !/^(?:[1-9]|[1-9][0-9]|1[0-9]{2}|2[0-4][0-9]|25[0-5])$/.test(scopeId ?? "")) return;

  try {
    const response = await authenticatedFetch(`/partials/scopes/${encodeURIComponent(scopeId)}`, {
      headers: { Accept: "text/html" },
      cache: "no-store",
    });
    if (!response.ok) return;
    slot.innerHTML = await response.text();
    const dialog = slot.querySelector("#scope-dialog");
    if (!dialog) return;
    dialog.showModal();
  } catch {
    // Keep the originating trace dialog usable when loading fails.
  }
}

async function openMetric(opener) {
  const seriesKey = opener.dataset.seriesKey;
  const slot = document.querySelector("#metric-modal-slot");
  if (!slot || !/^[0-9a-f]{32}$/i.test(seriesKey ?? "")) return;

  try {
    const response = await authenticatedFetch(`/partials/metrics/${encodeURIComponent(seriesKey)}`, {
      headers: { Accept: "text/html" },
      cache: "no-store",
    });
    if (!response.ok) return;
    slot.innerHTML = await response.text();
    const dialog = slot.querySelector("#metric-dialog");
    if (!dialog) return;
    formatTimestamps(dialog);
    renderMetricChart(dialog);
    dialog.showModal();
  } catch {
    // Keep the metric list usable when loading fails.
  }
}

document.addEventListener("click", (event) => {
  const target = event.target instanceof Element ? event.target : null;
  if (target?.closest("[data-status-open]")) openStatus();
  const scopeOpener = target?.closest("[data-scope-open]");
  if (scopeOpener) {
    event.preventDefault();
    openScope(scopeOpener);
    return;
  }
  const resourceOpener = target?.closest("[data-resource-open]");
  if (resourceOpener) {
    event.preventDefault();
    openResource(resourceOpener);
    return;
  }
  const metricOpener = target?.closest("[data-metric-open]");
  if (metricOpener) {
    openMetric(metricOpener);
    return;
  }
  const logOpener = target?.closest("[data-log-open]");
  if (logOpener) {
    openLog(logOpener);
    return;
  }
  const traceOpener = target?.closest("[data-trace-open]");
  if (traceOpener) openTrace(traceOpener);
});

document.addEventListener("keydown", (event) => {
  if (event.target instanceof Element && event.target.closest("[data-resource-open], [data-scope-open]")) return;
  const logTarget = event.target instanceof Element ? event.target.closest("[data-log-open]") : null;
  if (logTarget && (event.key === "Enter" || event.key === " ")) {
    event.preventDefault();
    openLog(logTarget);
    return;
  }
  const metricTarget = event.target instanceof Element ? event.target.closest("[data-metric-open]") : null;
  if (metricTarget && (event.key === "Enter" || event.key === " ")) {
    event.preventDefault();
    openMetric(metricTarget);
    return;
  }
  const target = event.target instanceof Element ? event.target.closest("[data-trace-open]") : null;
  if (target && (event.key === "Enter" || event.key === " ")) {
    event.preventDefault();
    openTrace(target);
  }
});

formatTimestamps();
decorateTelemetry();
initializeSignalFilters();
startLiveUpdates();
