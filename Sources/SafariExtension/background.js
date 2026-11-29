// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

(() => {
  const EXTENSION_VERSION = "2.6.0";
  const NATIVE_APP_ID = "fi.refineid.ReFineID";
  const DEFAULT_TIMEOUT_MS = 120000;
  const RESPONSE_GRACE_MS = 30000;
  const IOS_HANDOFF_KIND = "ios-app";
  const IOS_POLL_ACTION = "web-eid:ios-poll";
  const IOS_CANCEL_ACTION = "web-eid:ios-cancel";

  let nextOperationId = 1;
  let activeOp = null;

  function senderTabId(sender) {
    return sender && sender.tab && typeof sender.tab.id === "number" ? sender.tab.id : null;
  }

  function clearActiveOperation(expectedId) {
    if (expectedId !== undefined && (!activeOp || activeOp.id !== expectedId)) {
      return;
    }
    activeOp = null;
  }

  function hasLiveActiveOperation() {
    if (!activeOp) return false;
    if (activeOp.deadlineMs > 0 && Date.now() >= activeOp.deadlineMs + RESPONSE_GRACE_MS) {
      const expiredNonce = activeOp.isIOSHandoff ? activeOp.nonce : null;
      activeOp = null;
      if (expiredNonce) {
        sendNative({ command: "cancel", nonce: expiredNonce }).catch(() => {});
      }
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
    return Object.assign({}, reply, { action: `${action}-success` });
  }

  function matchesActiveIOSControlSender(message, sender) {
    if (!activeOp || !activeOp.isIOSHandoff) return false;
    if (typeof message.nonce !== "string" || !message.nonce || message.nonce !== activeOp.nonce) {
      return false;
    }
    const origin = extractHttpsOrigin(sender);
    if (!origin || origin !== activeOp.origin) return false;
    const tabId = senderTabId(sender);
    if (activeOp.tabId !== null && tabId !== activeOp.tabId) return false;
    return true;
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

  async function handleIOSPoll(message, sender) {
    if (!matchesActiveIOSControlSender(message, sender)) {
      return makeFailure(
        "web-eid:authenticate",
        "ERR_WEBEID_NATIVE_INVALID_ARGUMENT",
        "No matching active Web eID handoff"
      );
    }
    const opId = activeOp.id;
    const action = activeOp.action;
    const nonce = activeOp.nonce;
    try {
      const reply = await sendNative({ command: "poll", nonce });
      if (reply && reply.pending === true) {
        return { pending: true };
      }
      clearActiveOperation(opId);
      return formatNativeReply(action, reply);
    } catch (error) {
      clearActiveOperation(opId);
      return makeFailure(
        action,
        "ERR_WEBEID_NATIVE_FATAL",
        (error && error.message) || "Native Web eID poll failed"
      );
    }
  }

  async function handleIOSCancel(message, sender) {
    if (!matchesActiveIOSControlSender(message, sender)) {
      return makeFailure(
        "web-eid:authenticate",
        "ERR_WEBEID_NATIVE_INVALID_ARGUMENT",
        "No matching active Web eID handoff"
      );
    }
    const opId = activeOp.id;
    const action = activeOp.action;
    const nonce = activeOp.nonce;
    clearActiveOperation(opId);
    try {
      await sendNative({ command: "cancel", nonce });
    } catch (_error) {
      // Best effort cancellation of the native ceremony.
    }
    const isTimeout = message.reason === "timeout";
    return makeFailure(
      action,
      isTimeout ? "ERR_WEBEID_USER_TIMEOUT" : "ERR_WEBEID_USER_CANCELLED",
      isTimeout
        ? "Timed out waiting for user confirmation in RefineID"
        : "User cancelled the Web eID request"
    );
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

    const opId = nextOperationId++;
    activeOp = {
      id: opId,
      tabId: senderTabId(sender),
      origin,
      action,
      nonce: null,
      deadlineMs: Date.now() + timeout,
      isIOSHandoff: false,
    };
    let keepActiveForIOSHandoff = false;

    try {
      const reply = await sendNative(nativeRequest);
      if (
        reply &&
        reply.handoff === IOS_HANDOFF_KIND &&
        typeof reply.nonce === "string" &&
        typeof reply.launchUrl === "string"
      ) {
        if (!activeOp || activeOp.id !== opId) {
          sendNative({ command: "cancel", nonce: reply.nonce }).catch(() => {});
          return makeFailure(
            action,
            "ERR_WEBEID_USER_CANCELLED",
            "User cancelled the Web eID request"
          );
        }
        const effectiveTimeout =
          typeof reply.timeoutMs === "number" && reply.timeoutMs > 0 ? reply.timeoutMs : timeout;
        activeOp.nonce = reply.nonce;
        activeOp.deadlineMs = Date.now() + effectiveTimeout;
        activeOp.isIOSHandoff = true;
        keepActiveForIOSHandoff = true;
        return {
          handoff: IOS_HANDOFF_KIND,
          action,
          nonce: reply.nonce,
          launchUrl: reply.launchUrl,
          timeout: effectiveTimeout,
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
        clearActiveOperation(opId);
      }
    }
  }

  function cancelOrphanedIOSHandoffForTab(tabId) {
    if (!activeOp || !activeOp.isIOSHandoff || activeOp.tabId !== tabId) return;
    const nonceToCancel = activeOp.nonce;
    activeOp = null;
    if (nonceToCancel) {
      sendNative({ command: "cancel", nonce: nonceToCancel }).catch(() => {});
    }
  }

  if (browser.tabs && browser.tabs.onRemoved) {
    browser.tabs.onRemoved.addListener((tabId) => {
      cancelOrphanedIOSHandoffForTab(tabId);
    });
  }

  if (browser.tabs && browser.tabs.onUpdated) {
    browser.tabs.onUpdated.addListener((tabId, changeInfo) => {
      if (changeInfo && changeInfo.status === "loading") {
        cancelOrphanedIOSHandoffForTab(tabId);
      }
    });
  }

  browser.runtime.onMessage.addListener((message, sender, sendResponse) => {
    if (!message || typeof message.action !== "string") return false;

    let promise;
    if (message.action === "web-eid:status") {
      promise = handleStatus(message);
    } else if (message.action === IOS_POLL_ACTION) {
      promise = handleIOSPoll(message, sender);
    } else if (message.action === IOS_CANCEL_ACTION) {
      promise = handleIOSCancel(message, sender);
    } else {
      promise = handleInteractive(message, sender);
    }

    promise
      .then((response) => sendResponse(response))
      .catch((error) =>
        sendResponse(
          makeFailure(
            message.action,
            "ERR_WEBEID_UNKNOWN_ERROR",
            (error && error.message) || "Unexpected extension error"
          )
        )
      );

    return true;
  });
})();
