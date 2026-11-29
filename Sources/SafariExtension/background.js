// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

(() => {
  const EXTENSION_VERSION = "2.6.0";
  const NATIVE_APP_ID = "fi.refineid.ReFineID";
  const DEFAULT_TIMEOUT_MS = 120000;
  const IOS_HANDOFF_KIND = "ios-app";
  const IOS_POLL_ACTION = "web-eid:ios-poll";
  const IOS_CANCEL_ACTION = "web-eid:ios-cancel";

  let activeOperation = false;
  let activeNonce = null;
  let activeTabId = null;
  let activeDeadlineMs = 0;

  function clearActiveOperation(expectedNonce) {
    if (expectedNonce && activeNonce && activeNonce !== expectedNonce) {
      return;
    }
    activeOperation = false;
    activeNonce = null;
    activeTabId = null;
    activeDeadlineMs = 0;
  }

  function hasLiveActiveOperation() {
    if (!activeOperation) return false;
    if (activeDeadlineMs > 0 && Date.now() >= activeDeadlineMs) {
      clearActiveOperation();
      return false;
    }
    return true;
  }

  function makeFailure(initialAction, code, message, extra) {
    return {
      action: `${initialAction}-failure`,
      error: Object.assign(
        {
          code: code || "ERR_WEBEID_UNKNOWN_ERROR",
          message: message || "Web eID operation failed",
        },
        extra || {}
      ),
    };
  }

  function extractHttpsOrigin(sender) {
    const rawUrl = (sender && sender.url) || (sender && sender.tab && sender.tab.url);
    if (!rawUrl) return null;
    try {
      const parsed = new URL(rawUrl);
      if (parsed.protocol !== "https:") return null;
      return parsed.origin;
    } catch (_error) {
      return null;
    }
  }

  function sendNative(payload) {
    return new Promise((resolve, reject) => {
      try {
        const result = browser.runtime.sendNativeMessage(NATIVE_APP_ID, payload, (reply) => {
          if (browser.runtime.lastError) {
            reject(new Error(browser.runtime.lastError.message));
          } else {
            resolve(reply);
          }
        });
        if (result && typeof result.then === "function") {
          result.then(resolve, reject);
        }
      } catch (error) {
        reject(error);
      }
    });
  }

  function formatNativeReply(action, reply) {
    if (!reply || typeof reply !== "object") {
      return makeFailure(
        action,
        "ERR_WEBEID_NATIVE_UNAVAILABLE",
        "RefineID did not return a response"
      );
    }
    if (reply.error) {
      return makeFailure(action, reply.error.code, reply.error.message);
    }
    return Object.assign({ action: `${action}-success` }, reply);
  }

  async function handleStatus(message) {
    let reply;
    try {
      reply = await sendNative({ command: "status" });
    } catch (_error) {
      return makeFailure(
        "web-eid:status",
        "ERR_WEBEID_NATIVE_UNAVAILABLE",
        "RefineID native helper is unavailable",
        { extension: EXTENSION_VERSION, library: message.libraryVersion }
      );
    }
    if (!reply || typeof reply.version !== "string") {
      return makeFailure(
        "web-eid:status",
        "ERR_WEBEID_NATIVE_UNAVAILABLE",
        "RefineID native helper did not answer status",
        { extension: EXTENSION_VERSION, library: message.libraryVersion }
      );
    }
    return {
      action: "web-eid:status-success",
      library: message.libraryVersion || EXTENSION_VERSION,
      extension: EXTENSION_VERSION,
      nativeApp: reply.version,
    };
  }

  async function handleIOSPoll(message) {
    const originalAction = message.originalAction;
    const nonce = message.nonce;
    if (typeof originalAction !== "string" || typeof nonce !== "string" || !nonce) {
      return makeFailure(
        originalAction || "web-eid:authenticate",
        "ERR_WEBEID_NATIVE_INVALID_ARGUMENT",
        "Missing Web eID poll parameters"
      );
    }
    try {
      const reply = await sendNative({ command: "poll", nonce });
      if (reply && reply.pending === true) {
        return { pending: true };
      }
      clearActiveOperation(nonce);
      return formatNativeReply(originalAction, reply);
    } catch (error) {
      clearActiveOperation(nonce);
      return makeFailure(
        originalAction,
        "ERR_WEBEID_NATIVE_FATAL",
        (error && error.message) || "Native Web eID poll failed"
      );
    }
  }

  async function handleIOSCancel(message) {
    const originalAction = message.originalAction || "web-eid:authenticate";
    const nonce = message.nonce;
    if (typeof nonce === "string" && nonce) {
      try {
        await sendNative({ command: "cancel", nonce });
      } catch (_error) {
        // Best effort cleanup of any unconsumed request.
      }
      clearActiveOperation(nonce);
    } else {
      clearActiveOperation();
    }
    const code =
      message.reason === "timeout" ? "ERR_WEBEID_USER_TIMEOUT" : "ERR_WEBEID_USER_CANCELLED";
    const text =
      message.reason === "timeout"
        ? "Timed out waiting for user confirmation in RefineID"
        : "User cancelled the Web eID request";
    return makeFailure(originalAction, code, text);
  }

  async function handleInteractive(message, sender) {
    const action = message.action;
    const origin = extractHttpsOrigin(sender);
    if (!origin) {
      return makeFailure(
        action,
        "ERR_WEBEID_CONTEXT_INSECURE",
        "Web eID requires an HTTPS origin"
      );
    }

    if (hasLiveActiveOperation()) {
      return makeFailure(
        action,
        "ERR_WEBEID_ACTION_PENDING",
        "Another Web eID operation is already in progress"
      );
    }

    const options = message.options || {};
    const timeout =
      typeof options.userInteractionTimeout === "number" && options.userInteractionTimeout > 0
        ? options.userInteractionTimeout
        : DEFAULT_TIMEOUT_MS;
    const lang = typeof options.lang === "string" && options.lang ? options.lang : undefined;

    let nativeRequest;
    if (action === "web-eid:authenticate") {
      nativeRequest = {
        command: "authenticate",
        timeout,
        arguments: Object.assign(
          { origin, challengeNonce: message.challengeNonce },
          lang ? { lang } : {}
        ),
      };
    } else if (action === "web-eid:get-signing-certificate") {
      nativeRequest = {
        command: "get-signing-certificate",
        timeout,
        arguments: Object.assign({ origin }, lang ? { lang } : {}),
      };
    } else if (action === "web-eid:sign") {
      nativeRequest = {
        command: "sign",
        timeout,
        arguments: Object.assign(
          {
            origin,
            certificate: message.certificate,
            hash: message.hash,
            hashFunction: message.hashFunction,
          },
          lang ? { lang } : {}
        ),
      };
    } else {
      return makeFailure(action, "ERR_WEBEID_NATIVE_INVALID_ARGUMENT", "Unsupported Web eID action");
    }

    activeOperation = true;
    activeNonce = null;
    activeTabId = sender && sender.tab && typeof sender.tab.id === "number" ? sender.tab.id : null;
    activeDeadlineMs = Date.now() + timeout;
    let keepActiveForIOSHandoff = false;

    try {
      const reply = await sendNative(nativeRequest);
      if (
        reply &&
        reply.handoff === IOS_HANDOFF_KIND &&
        typeof reply.nonce === "string" &&
        typeof reply.launchUrl === "string"
      ) {
        activeNonce = reply.nonce;
        keepActiveForIOSHandoff = true;
        return {
          handoff: IOS_HANDOFF_KIND,
          action,
          nonce: reply.nonce,
          launchUrl: reply.launchUrl,
          timeout,
        };
      }
      return formatNativeReply(action, reply);
    } catch (error) {
      return makeFailure(
        action,
        "ERR_WEBEID_NATIVE_FATAL",
        (error && error.message) || "Native Web eID communication failed"
      );
    } finally {
      if (!keepActiveForIOSHandoff) {
        clearActiveOperation();
      }
    }
  }

  if (browser.tabs && browser.tabs.onRemoved) {
    browser.tabs.onRemoved.addListener((tabId) => {
      if (activeOperation && activeTabId !== null && tabId === activeTabId) {
        const nonceToCancel = activeNonce;
        clearActiveOperation();
        if (nonceToCancel) {
          sendNative({ command: "cancel", nonce: nonceToCancel }).catch(() => {});
        }
      }
    });
  }

  browser.runtime.onMessage.addListener((message, sender, sendResponse) => {
    if (!message || typeof message.action !== "string") return false;

    let promise;
    if (message.action === "web-eid:status") {
      promise = handleStatus(message);
    } else if (message.action === IOS_POLL_ACTION) {
      promise = handleIOSPoll(message);
    } else if (message.action === IOS_CANCEL_ACTION) {
      promise = handleIOSCancel(message);
    } else {
      promise = handleInteractive(message, sender);
    }

    promise
      .then((response) => sendResponse(response))
      .catch((error) =>
        sendResponse(
          makeFailure(
            message.originalAction || message.action,
            "ERR_WEBEID_UNKNOWN_ERROR",
            (error && error.message) || "Unexpected extension error"
          )
        )
      );

    return true;
  });
})();
