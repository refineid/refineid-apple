// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

(() => {
  const WEBEID_PREFIX = "web-eid:";
  const RESPONSE_SUFFIXES = ["-ack", "-success", "-failure"];
  const INITIAL_ACTIONS = new Set([
    "web-eid:status",
    "web-eid:authenticate",
    "web-eid:get-signing-certificate",
    "web-eid:sign",
  ]);
  const IOS_HANDOFF_KIND = "ios-app";
  // Mirrors WebEidValues.iosLaunchURL(nonce:) (`refineid://web-eid?nonce=<UUID>`).
  const IOS_LAUNCH_PREFIX = "refineid://web-eid?nonce=";
  const IOS_POLL_ACTION = "web-eid:ios-poll";
  const IOS_CANCEL_ACTION = "web-eid:ios-cancel";
  const IOS_POLL_INTERVAL_MS = 350;
  const RUNTIME_RETRY_DELAY_MS = 150;
  const RUNTIME_CONTROL_TIMEOUT_MS = 10000;
  const MAX_CONSECUTIVE_POLL_ERRORS = 5;
  const UUID_PATTERN =
    /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/;

  let activeHandoffAbort = null;

  function delay(ms) {
    return new Promise((resolve) => window.setTimeout(resolve, ms));
  }

  function sendMessageWithTimeout(payload, timeoutMs) {
    const request = browser.runtime.sendMessage(payload);
    if (!timeoutMs || timeoutMs <= 0) {
      return request;
    }
    return new Promise((resolve, reject) => {
      let settled = false;
      const timer = window.setTimeout(() => {
        if (!settled) {
          settled = true;
          reject(new Error("Extension runtime message timed out"));
        }
      }, timeoutMs);
      Promise.resolve(request).then(
        (value) => {
          if (!settled) {
            settled = true;
            window.clearTimeout(timer);
            resolve(value);
          }
        },
        (error) => {
          if (!settled) {
            settled = true;
            window.clearTimeout(timer);
            reject(error);
          }
        }
      );
    });
  }

  async function sendRuntimeMessage(payload, retries, timeoutMs) {
    let lastError = null;
    for (let attempt = 0; attempt <= retries; attempt += 1) {
      try {
        const response = await sendMessageWithTimeout(payload, timeoutMs);
        if (response !== undefined) {
          return response;
        }
        lastError = new Error("Extension background did not reply");
      } catch (error) {
        lastError = error;
      }
      if (attempt < retries) {
        await delay(RUNTIME_RETRY_DELAY_MS);
      }
    }
    throw lastError || new Error("Extension bridge failed");
  }

  function localized(key, fallback) {
    try {
      if (browser && browser.i18n && typeof browser.i18n.getMessage === "function") {
        const value = browser.i18n.getMessage(key);
        if (value) return value;
      }
    } catch (_error) {
      // Fall back to English copy when extension i18n is unavailable.
    }
    return fallback;
  }

  function isInitialWebEidMessage(event) {
    if (event.source !== window) return false;
    if (event.origin !== window.location.origin) return false;
    const action = event.data && event.data.action;
    if (typeof action !== "string" || !action.startsWith(WEBEID_PREFIX)) return false;
    if (action === "web-eid:warning") return false;
    if (RESPONSE_SUFFIXES.some((suffix) => action.endsWith(suffix))) return false;
    return INITIAL_ACTIONS.has(action);
  }

  function createHandoffBanner(launchUrl, origin, onCancel) {
    const host = document.createElement("div");
    host.style.all = "initial";
    host.style.position = "fixed";
    host.style.inset = "0";
    host.style.zIndex = "2147483647";
    host.style.pointerEvents = "none";

    const shadow = host.attachShadow({ mode: "closed" });
    const style = document.createElement("style");
    style.textContent = `
      :host { all: initial; }
      .backdrop {
        position: fixed;
        inset: 0;
        display: flex;
        align-items: flex-end;
        justify-content: center;
        padding: 16px 16px calc(16px + env(safe-area-inset-bottom, 0px));
        background: rgba(0, 0, 0, 0.28);
        pointer-events: auto;
        font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
      }
      .card {
        width: 100%;
        max-width: 420px;
        border-radius: 18px;
        padding: 18px;
        background: #ffffff;
        color: #111111;
        box-shadow: 0 12px 36px rgba(0, 0, 0, 0.24);
        box-sizing: border-box;
      }
      .title {
        margin: 0 0 6px;
        font-size: 17px;
        font-weight: 600;
        line-height: 1.3;
      }
      .origin {
        margin: 0 0 14px;
        font-size: 14px;
        color: #555555;
        word-break: break-all;
      }
      .actions {
        display: flex;
        flex-direction: column;
        gap: 10px;
      }
      .primary {
        display: block;
        width: 100%;
        padding: 12px 16px;
        border-radius: 12px;
        background: #007aff;
        color: #ffffff;
        font-size: 16px;
        font-weight: 600;
        text-align: center;
        text-decoration: none;
        box-sizing: border-box;
      }
      .secondary {
        width: 100%;
        padding: 11px 16px;
        border: none;
        border-radius: 12px;
        background: #eef0f4;
        color: #111111;
        font-size: 16px;
        font-weight: 500;
        cursor: pointer;
        box-sizing: border-box;
      }
      @media (prefers-color-scheme: dark) {
        .card {
          background: #1c1c1e;
          color: #f2f2f7;
        }
        .origin {
          color: #aeaeb2;
        }
        .secondary {
          background: #2c2c2e;
          color: #f2f2f7;
        }
      }
    `;

    const backdrop = document.createElement("div");
    backdrop.className = "backdrop";
    const card = document.createElement("div");
    card.className = "card";
    card.setAttribute("role", "dialog");
    card.setAttribute("aria-modal", "true");

    const title = document.createElement("p");
    title.className = "title";
    title.textContent = localized("handoff_title", "Continue in RefineID");

    const originText = document.createElement("p");
    originText.className = "origin";
    originText.textContent = origin;

    const actions = document.createElement("div");
    actions.className = "actions";

    const openLink = document.createElement("a");
    openLink.className = "primary";
    openLink.href = launchUrl;
    openLink.textContent = localized("handoff_open_button", "Open RefineID");

    const cancelButton = document.createElement("button");
    cancelButton.className = "secondary";
    cancelButton.type = "button";
    cancelButton.textContent = localized("handoff_cancel_button", "Cancel");
    cancelButton.addEventListener("click", onCancel);

    actions.appendChild(openLink);
    actions.appendChild(cancelButton);
    card.appendChild(title);
    card.appendChild(originText);
    card.appendChild(actions);
    backdrop.appendChild(card);
    shadow.appendChild(style);
    shadow.appendChild(backdrop);

    const mountPoint = document.body || document.documentElement;
    if (mountPoint) {
      mountPoint.appendChild(host);
    }

    return { host, openLink };
  }

  function makeCancelFallback(action, reason) {
    const isTimeout = reason === "timeout";
    return {
      action: `${action}-failure`,
      error: {
        code: isTimeout ? "ERR_WEBEID_USER_TIMEOUT" : "ERR_WEBEID_USER_CANCELLED",
        message: isTimeout
          ? "Timed out waiting for user confirmation in RefineID"
          : "User cancelled the Web eID request",
      },
    };
  }

  function runIOSHandoff(handoff, targetOrigin) {
    if (
      typeof handoff.nonce !== "string" ||
      !UUID_PATTERN.test(handoff.nonce) ||
      handoff.launchUrl !== `${IOS_LAUNCH_PREFIX}${handoff.nonce}`
    ) {
      window.postMessage(
        {
          action: `${handoff.action}-failure`,
          error: {
            code: "ERR_WEBEID_NATIVE_FATAL",
            message: "Invalid RefineID handoff URL",
          },
        },
        targetOrigin
      );
      return;
    }

    if (activeHandoffAbort) {
      activeHandoffAbort();
      activeHandoffAbort = null;
    }

    const deadlineMs =
      typeof handoff.expiresAtMs === "number" && handoff.expiresAtMs > 0
        ? handoff.expiresAtMs
        : Date.now() + 120000;
    let finished = false;
    let polling = false;
    let consecutivePollErrors = 0;
    let timerId = null;

    const finish = (response) => {
      if (finished) return;
      finished = true;
      cleanup();
      if (response) {
        window.postMessage(response, targetOrigin);
      }
    };

    const cancel = async (reason) => {
      if (finished) return;
      finished = true;
      cleanup();
      const fallback = makeCancelFallback(handoff.action, reason);
      try {
        const reply = await browser.runtime.sendMessage({
          action: IOS_CANCEL_ACTION,
          expectedAction: handoff.action,
          nonce: handoff.nonce,
          reason,
        });
        window.postMessage(reply || fallback, targetOrigin);
      } catch (_error) {
        window.postMessage(fallback, targetOrigin);
      }
    };

    const banner = createHandoffBanner(handoff.launchUrl, targetOrigin, () => {
      cancel("cancelled");
    });

    const pollOnce = async () => {
      if (finished || polling) return;
      const expired = Date.now() >= deadlineMs;
      polling = true;
      try {
        // Always check for a timely completed response before timing out.
        const reply = await sendRuntimeMessage(
          {
            action: IOS_POLL_ACTION,
            expectedAction: handoff.action,
            nonce: handoff.nonce,
          },
          0,
          RUNTIME_CONTROL_TIMEOUT_MS
        );
        if (finished) return;
        if (reply && reply.transportError === true) {
          throw new Error(
            (reply.error && reply.error.message) || "Native Web eID poll failed"
          );
        }
        consecutivePollErrors = 0;
        if (reply && reply.pending === true) {
          if (expired) {
            cancel("timeout");
          }
          return;
        }
        finish(reply);
      } catch (error) {
        if (finished) return;
        if (expired) {
          cancel("timeout");
          return;
        }
        consecutivePollErrors += 1;
        if (consecutivePollErrors < MAX_CONSECUTIVE_POLL_ERRORS) {
          return;
        }
        finish({
          action: `${handoff.action}-failure`,
          error: {
            code: "ERR_WEBEID_UNKNOWN_ERROR",
            message: (error && error.message) || "Extension bridge failed",
          },
        });
      } finally {
        polling = false;
      }
    };

    const onVisibility = () => {
      if (document.visibilityState === "visible") {
        pollOnce();
      }
    };
    const onFocus = () => {
      pollOnce();
    };

    const cleanup = () => {
      if (timerId !== null) {
        window.clearInterval(timerId);
        timerId = null;
      }
      document.removeEventListener("visibilitychange", onVisibility);
      window.removeEventListener("focus", onFocus);
      window.removeEventListener("pageshow", onFocus);
      if (banner.host && banner.host.parentNode) {
        banner.host.parentNode.removeChild(banner.host);
      }
      if (activeHandoffAbort === abortReplaced) {
        activeHandoffAbort = null;
      }
    };

    const abortReplaced = () => {
      cancel("cancelled");
    };

    activeHandoffAbort = abortReplaced;
    document.addEventListener("visibilitychange", onVisibility);
    window.addEventListener("focus", onFocus);
    window.addEventListener("pageshow", onFocus);
    timerId = window.setInterval(() => {
      if (document.visibilityState === "visible" || Date.now() >= deadlineMs) {
        pollOnce();
      }
    }, IOS_POLL_INTERVAL_MS);

    try {
      banner.openLink.click();
    } catch (_error) {
      // The explicit Open RefineID link remains visible for a direct tap.
    }
  }

  // The handler returns unless isInitialWebEidMessage accepts the event,
  // which checks event.source, event.origin and the action allowlist.
  // nosemgrep: insufficient-postmessage-origin-validation
  window.addEventListener("message", async (event) => {
    if (!isInitialWebEidMessage(event)) return;

    const action = event.data.action;
    if (!window.isSecureContext) {
      window.postMessage(
        {
          action: `${action}-failure`,
          error: {
            code: "ERR_WEBEID_CONTEXT_INSECURE",
            message: "Web eID requires a secure HTTPS context",
          },
        },
        event.origin
      );
      return;
    }

    window.postMessage({ action: `${action}-ack` }, event.origin);

    try {
      const isStatus = action === "web-eid:status";
      const retries = isStatus ? 1 : 0;
      const timeoutMs = isStatus ? RUNTIME_CONTROL_TIMEOUT_MS : 0;
      const response = await sendRuntimeMessage(event.data, retries, timeoutMs);
      if (response && response.handoff === IOS_HANDOFF_KIND) {
        runIOSHandoff(response, event.origin);
        return;
      }
      if (response) {
        window.postMessage(response, event.origin);
      }
    } catch (error) {
      window.postMessage(
        {
          action: `${action}-failure`,
          error: {
            code:
              action === "web-eid:status"
                ? "ERR_WEBEID_NATIVE_UNAVAILABLE"
                : "ERR_WEBEID_UNKNOWN_ERROR",
            message: (error && error.message) || "Extension bridge failed",
          },
        },
        event.origin
      );
    }
  });
})();
