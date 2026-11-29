// Copyright 2026 Petri Koistinen. Licensed under the Apache License, Version 2.0.

(() => {
  const EXTENSION_VERSION = "2.6.0";
  const NATIVE_APP_ID = "fi.refineid.ReFineID";
  const DEFAULT_TIMEOUT_MS = 120000;
  // Mirrors WebEidValues.responseDeliveryGraceSeconds (30 s).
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
      const expired = activeOp;
      activeOp = null;
      if (expired.isIOSHandoff && expired.nonce) {
        sendNative({
          command: "cancel",
          nonce: expired.nonce,
          origin: expired.origin,
          tabId: expired.tabId,
        }).catch(() => {});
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
    const cleaned = Object.assign({}, reply);
    delete cleaned.handoffAction;
    return Object.assign(cleaned, { action: `${action}-success` });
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
    const origin = extractHttpsOrigin(sender);
    const tabId = senderTabId(sender);
    const nonce = typeof message.nonce === "string" ? message.nonce : "";
    const fallbackAction =
      typeof message.expectedAction === "string" ? message.expectedAction : "web-eid:authenticate";
    if (!origin || !nonce) {
      return makeFailure(
        fallbackAction,
        "ERR_WEBEID_NATIVE_INVALID_ARGUMENT",
        "No matching active Web eID handoff"
      );
    }
    // Validate against persisted App Group handoff binding in the native handler
    // so polling still succeeds if iOS evicts this non-persistent background page
    // while RefineID is in the foreground.
    const capturedOpId = activeOp && activeOp.nonce === nonce ? activeOp.id : undefined;
    const payload = { command: "poll", nonce, origin };
    if (tabId !== null) {
      payload.tabId = tabId;
    }
    try {
      const reply = await sendNative(payload);
      if (reply && reply.pending === true) {
        return { pending: true };
      }
      if (capturedOpId !== undefined) {
        clearActiveOperation(capturedOpId);
      }
      const action =
        reply && typeof reply.handoffAction === "string" ? reply.handoffAction : fallbackAction;
      return formatNativeReply(action, reply);
    } catch (error) {
      return Object.assign(
        makeFailure(
          fallbackAction,
          "ERR_WEBEID_NATIVE_FATAL",
          (error && error.message) || "Native Web eID poll failed"
        ),
        { transportError: true }
      );
    }
  }

  async function handleIOSCancel(message, sender) {
    const origin = extractHttpsOrigin(sender);
    const tabId = senderTabId(sender);
    const nonce = typeof message.nonce === "string" ? message.nonce : "";
    const fallbackAction =
      typeof message.expectedAction === "string" ? message.expectedAction : "web-eid:authenticate";
    if (activeOp && activeOp.nonce === nonce) {
      clearActiveOperation(activeOp.id);
    }
    let resolvedAction = fallbackAction;
    if (origin && nonce) {
      const payload = { command: "cancel", nonce, origin };
      if (tabId !== null) {
        payload.tabId = tabId;
      }
      try {
        const reply = await sendNative(payload);
        if (reply && typeof reply.handoffAction === "string") {
          resolvedAction = reply.handoffAction;
        }
      } catch (_error) {
        // Best effort cancellation of the native ceremony.
      }
    }
    const isTimeout = message.reason === "timeout";
    return makeFailure(
      resolvedAction,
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
    const tabId = senderTabId(sender);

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
    if (tabId !== null) {
      nativeRequest.tabId = tabId;
    }

    const opId = nextOperationId++;
    const requestId =
      typeof crypto !== "undefined" && typeof crypto.randomUUID === "function"
        ? crypto.randomUUID()
        : `req-${Date.now()}-${opId}`;
    nativeRequest.requestId = requestId;
    activeOp = {
      id: opId,
      requestId,
      tabId,
      origin,
      action,
      nonce: null,
      deadlineMs: Date.now() + timeout,
      isIOSHandoff: false,
      tabInvalidated: false,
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
        if (!activeOp || activeOp.id !== opId || activeOp.tabInvalidated) {
          const cancelPayload = { command: "cancel", nonce: reply.nonce, origin };
          if (tabId !== null) {
            cancelPayload.tabId = tabId;
          }
          sendNative(cancelPayload).catch(() => {});
          return makeFailure(
            action,
            "ERR_WEBEID_USER_CANCELLED",
            "User cancelled the Web eID request"
          );
        }
        const expiresAtMs =
          typeof reply.expiresAtMs === "number" && reply.expiresAtMs > 0
            ? reply.expiresAtMs
            : Date.now() + timeout;
        activeOp.nonce = reply.nonce;
        activeOp.deadlineMs = expiresAtMs;
        activeOp.isIOSHandoff = true;
        keepActiveForIOSHandoff = true;
        return {
          handoff: IOS_HANDOFF_KIND,
          action,
          nonce: reply.nonce,
          launchUrl: reply.launchUrl,
          expiresAtMs,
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

  function handleTabInvalidated(tabId) {
    if (!activeOp || activeOp.tabId !== tabId) return;
    if (activeOp.isIOSHandoff) {
      const target = activeOp;
      activeOp = null;
      if (target.nonce) {
        const cancelPayload = { command: "cancel", nonce: target.nonce, origin: target.origin };
        if (target.tabId !== null) {
          cancelPayload.tabId = target.tabId;
        }
        sendNative(cancelPayload).catch(() => {});
      }
    } else {
      // Mark invalidated so a late iOS handoff reply does not install a stranded session,
      // and cancel any active iOS native token authentication bound to this request.
      activeOp.tabInvalidated = true;
      const cancelPayload = {
        command: "cancel-native",
        requestId: activeOp.requestId,
        origin: activeOp.origin,
      };
      if (activeOp.tabId !== null) {
        cancelPayload.tabId = activeOp.tabId;
      }
      sendNative(cancelPayload).catch(() => {});
    }
  }

  if (browser.tabs && browser.tabs.onRemoved) {
    browser.tabs.onRemoved.addListener((tabId) => {
      handleTabInvalidated(tabId);
    });
  }

  if (browser.tabs && browser.tabs.onUpdated) {
    browser.tabs.onUpdated.addListener((tabId, changeInfo) => {
      if (changeInfo && changeInfo.status === "loading") {
        handleTabInvalidated(tabId);
      }
    });
  }

  browser.runtime.onMessage.addListener((message, sender) => {
    if (!message || typeof message.action !== "string") return undefined;

    return Promise.resolve()
      .then(() => {
        if (message.action === "web-eid:status") {
          return handleStatus(message);
        }
        if (message.action === IOS_POLL_ACTION) {
          return handleIOSPoll(message, sender);
        }
        if (message.action === IOS_CANCEL_ACTION) {
          return handleIOSCancel(message, sender);
        }
        return handleInteractive(message, sender);
      })
      .catch((error) =>
        makeFailure(
          message.expectedAction || message.action,
          "ERR_WEBEID_UNKNOWN_ERROR",
          (error && error.message) || "Unexpected extension error"
        )
      );
  });
})();
