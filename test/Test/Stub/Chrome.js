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

let languageModelAvailability = "unavailable";
let holdPrompts = false;
let heldPromptResolvers = [];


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

const makeSession = () => ({
  prompt: (_text, _options) =>
    new Promise((resolve) => {
      if (holdPrompts) heldPromptResolvers.push(resolve);
      else resolve('{"show": false}');
    }),
  clone: () => Promise.resolve(makeSession()),
  destroy: () => Promise.resolve(),
  inputUsage: 0,
  inputQuota: 1024,
});

const reset = () => {
  syncStore = {};
  sessionStore = {};
  offscreenContextsPresent = true;
  sentLog = [];
  pendingSends = [];
  nextSendId = 0;
  languageModelAvailability = "unavailable";
  holdPrompts = false;
  const held = heldPromptResolvers;
  heldPromptResolvers = [];
  for (const resolve of held) resolve('{"show": false}');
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
        offscreenContextsPresent = true;
        return Promise.resolve();
      },
      closeDocument: () => {
        offscreenContextsPresent = false;
        return Promise.resolve();
      },
    },
  };

  // Offscreen session initialization probes the Gemini Nano API. The default keeps
  // the documented "unavailable" fallback; scenarios that need real evaluation opt
  // in with setLanguageModelAvailability and can hold prompts with setHoldPrompts.
  globalThis.LanguageModel = {
    availability: () => Promise.resolve(languageModelAvailability),
    create: () => Promise.resolve(makeSession()),
    params: () => Promise.resolve({}),
  };
};

const uninstall = () => {
  restoreGlobals();
  reset();
};

const sendCount = () => sentLog.length;

const pendingCount = () => pendingSends.length;

const sentMessages = () => sentLog.map((entry) => clone(entry.message));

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

const chromePresent = () => typeof globalThis.chrome !== "undefined";

const languageModelPresent = () => typeof globalThis.LanguageModel !== "undefined";

const setLanguageModelAvailability = (availability) => () => {
  languageModelAvailability = availability;
};

const setHoldPrompts = (hold) => () => {
  holdPrompts = hold;
};

const releaseHeldPrompts = () => {
  const held = heldPromptResolvers;
  heldPromptResolvers = [];
  for (const resolve of held) resolve('{"show": false}');
};

const heldPromptCount = () => heldPromptResolvers.length;

export {
  install,
  uninstall,
  sendCount,
  pendingCount,
  sentMessages,
  resolveSend,
  resolveAllPending,
  setOffscreenContextsPresent,
  chromePresent,
  languageModelPresent,
  setLanguageModelAvailability,
  setHoldPrompts,
  releaseHeldPrompts,
  heldPromptCount,
};
