// Minimal fake DOM node used by the content script tests.
//
// Production code (Content.DomManipulator, FFI.WebApi) only touches a small
// surface: dataset, isConnected, querySelector, addEventListener, prepend,
// className/innerHTML. Those are provided here so the real code path can run
// under Node.

const makeElement = () => {
  const element = {
    dataset: {},
    isConnected: true,
    className: "",
    innerHTML: "",
    parentNode: null,
    children: [],
    querySelector: (_selector) => null,
    querySelectorAll: (_selector) => [],
    addEventListener: (_type, _handler) => {},
    removeEventListener: (_type, _handler) => {},
    prepend: (child) => {
      element.children.unshift(child);
      child.parentNode = element;
    },
    appendChild: (child) => {
      element.children.push(child);
      child.parentNode = element;
    },
  };
  return element;
};

let documentCaptured = false;
let savedDocument;

const newElement = () => makeElement();

const install = () => {
  // Capture once, even when `document` is absent (descriptor is undefined).
  if (!documentCaptured) {
    savedDocument = Object.getOwnPropertyDescriptor(globalThis, "document");
    documentCaptured = true;
  }
  globalThis.document = {
    createElement: (_tag) => makeElement(),
    querySelector: (_selector) => null,
    body: makeElement(),
  };
};

// No-op when nothing was captured, so an unmatched uninstall cannot install the
// stub or delete an unrelated global.
const uninstall = () => {
  if (!documentCaptured) return;
  if (savedDocument) {
    Object.defineProperty(globalThis, "document", savedDocument);
  } else {
    delete globalThis.document;
  }
  savedDocument = undefined;
  documentCaptured = false;
};

const documentPresent = () => typeof globalThis.document !== "undefined";

export { newElement, install, uninstall, documentPresent };
