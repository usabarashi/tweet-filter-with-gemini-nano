// Test-side stand-in for the Chrome extension APIs used by production code.
//
// Only the browser boundary is faked: production modules (Background.Main,
// Background.MessageHandler, Background.CacheManager, Background.OffscreenManager,
// Shared.Storage, Shared.Messaging.Client, ...) run unmodified against this stub.
//
// Design notes:
//   - chrome.runtime.sendMessage never resolves on its own. The test decides when
//     (and with what) to resolve a send, which is what makes "hold the transport"
//     traces deterministic. Every send is recorded with a stable index.
//   - storage.sync / storage.session are in-memory maps with Chrome's merge
//     semantics for set() and "only present keys" semantics for get().
//   - Values are cloned on the way in and out so tests cannot accidentally share
//     object identity with production code.

let syncStore = {};
let sessionStore = {};

let offscreenContextsPresent = true;
let sentLog = [];
let pendingSends = [];
let nextSendId = 0;

let createdDocuments = 0;
let closedDocuments = 0;

const clone = (value) => {
  if (value === undefined) return undefined;
  if (typeof structuredClone === "function") return structuredClone(value);
  return JSON.parse(JSON.stringify(value));
};

const lookupKeys = (store, keys) => {
  const result = {};
  const requested =
    keys == null
      ? Object.keys(store)
      : Array.isArray(keys)
        ? keys
        : typeof keys === "string"
          ? [keys]
          : Object.keys(keys);
  for (const key of requested) {
    if (Object.prototype.hasOwnProperty.call(store, key)) {
      result[key] = clone(store[key]);
    }
  }
  return result;
};

const reset = () => {
  syncStore = {};
  sessionStore = {};
  offscreenContextsPresent = true;
  sentLog = [];
  pendingSends = [];
  nextSendId = 0;
  createdDocuments = 0;
  closedDocuments = 0;
};

// Globals replaced by the stub are captured so uninstall() can restore whatever
// was there before instead of assuming absence.
const capturedGlobals = {};

const captureGlobal = (key) => {
  if (!Object.prototype.hasOwnProperty.call(capturedGlobals, key)) {
    capturedGlobals[key] = Object.getOwnPropertyDescriptor(globalThis, key);
  }
};

const restoreGlobals = () => {
  for (const key of Object.keys(capturedGlobals)) {
    const descriptor = capturedGlobals[key];
    if (descriptor) {
      Object.defineProperty(globalThis, key, descriptor);
    } else {
      delete globalThis[key];
    }
    delete capturedGlobals[key];
  }
};

const install = () => {
  reset();
  captureGlobal("chrome");
  captureGlobal("LanguageModel");
  globalThis.chrome = {
    runtime: {
      id: "test-extension-id",
      lastError: undefined,
      getContexts: (_filter) =>
        Promise.resolve(
          offscreenContextsPresent ? [{ contextType: "OFFSCREEN_DOCUMENT" }] : []
        ),
      sendMessage: (message) => {
        const id = nextSendId++;
        const record = { id, message: clone(message) };
        sentLog.push(record);
        return new Promise((resolve, reject) => {
          pendingSends.push({ ...record, resolve, reject });
        });
      },
      onMessage: {
        addListener: () => {},
        removeListener: () => {},
      },
    },
    storage: {
      sync: {
        get: (keys) => Promise.resolve(lookupKeys(syncStore, keys)),
        set: (items) => {
          Object.assign(syncStore, clone(items));
          return Promise.resolve();
        },
        remove: (keys) => {
          for (const key of Array.isArray(keys) ? keys : [keys]) delete syncStore[key];
          return Promise.resolve();
        },
      },
      session: {
        get: (keys) => Promise.resolve(lookupKeys(sessionStore, keys)),
        set: (items) => {
          Object.assign(sessionStore, clone(items));
          return Promise.resolve();
        },
        remove: (keys) => {
          for (const key of Array.isArray(keys) ? keys : [keys]) delete sessionStore[key];
          return Promise.resolve();
        },
      },
      onChanged: {
        addListener: () => {},
        removeListener: () => {},
      },
    },
    offscreen: {
      createDocument: () => {
        createdDocuments += 1;
        offscreenContextsPresent = true;
        return Promise.resolve();
      },
      closeDocument: () => {
        closedDocuments += 1;
        offscreenContextsPresent = false;
        return Promise.resolve();
      },
    },
  };

  // Offscreen session initialization probes the Gemini Nano API. No model is
  // available in Node, so report "unavailable" and let production code take its
  // documented fallback path.
  globalThis.LanguageModel = {
    availability: () => Promise.resolve("unavailable"),
    create: () => Promise.reject(new Error("LanguageModel is not available in tests")),
  };
};

const uninstall = () => {
  restoreGlobals();
  reset();
};

const sendCount = () => sentLog.length;

const pendingCount = () => pendingSends.length;

const sentMessages = () => sentLog.map((entry) => clone(entry.message));

const pendingMessages = () => pendingSends.map((entry) => clone(entry.message));

// Resolve the pending send with the given index. Returns true when it was still open.
const resolveSend = (id) => (response) => () => {
  const index = pendingSends.findIndex((entry) => entry.id === id && !entry.settled);
  if (index < 0) return false;
  const entry = pendingSends[index];
  entry.settled = true;
  pendingSends.splice(index, 1);
  entry.resolve(response);
  return true;
};

const resolveAllPending = (response) => () => {
  const open = pendingSends;
  pendingSends = [];
  for (const entry of open) {
    entry.settled = true;
    entry.resolve(response);
  }
};

const setOffscreenContextsPresent = (present) => () => {
  offscreenContextsPresent = present;
};

const sessionStoreKeys = () => Object.keys(sessionStore);

const chromePresent = () => typeof globalThis.chrome !== "undefined";

const languageModelPresent = () => typeof globalThis.LanguageModel !== "undefined";

const createdDocumentCount = () => createdDocuments;

const closedDocumentCount = () => closedDocuments;

export {
  install,
  uninstall,
  reset,
  sendCount,
  pendingCount,
  sentMessages,
  pendingMessages,
  resolveSend,
  resolveAllPending,
  setOffscreenContextsPresent,
  sessionStoreKeys,
  chromePresent,
  languageModelPresent,
  createdDocumentCount,
  closedDocumentCount,
};
