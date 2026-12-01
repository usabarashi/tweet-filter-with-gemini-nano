-- | Test-side stand-in for the `chrome.*` APIs (see Chrome.js).
-- |
-- | This is the only faked boundary in the TLA+ trace replay tests: production
-- | modules are imported and executed unmodified, and their observable effects on
-- | the browser API are asserted here.
module Test.Stub.Chrome
  ( install
  , uninstall
  , reset
  , sendCount
  , pendingCount
  , sentMessages
  , pendingMessages
  , resolveSend
  , resolveAllPending
  , setOffscreenContextsPresent
  , sessionStoreKeys
  , chromePresent
  , languageModelPresent
  , createdDocumentCount
  , closedDocumentCount
  ) where

import Prelude

import Effect (Effect)
import Foreign (Foreign)

-- | Install an in-memory chrome stub (and a LanguageModel stub that reports
-- | "unavailable") on globalThis. Resets all recorded state.
foreign import install :: Effect Unit

-- | Remove the stubs and clear recorded state.
foreign import uninstall :: Effect Unit

-- | Clear stores and recordings, keeping the stub installed.
foreign import reset :: Effect Unit

-- | Number of `chrome.runtime.sendMessage` calls made by production code.
foreign import sendCount :: Effect Int

-- | Number of sends still waiting for a response.
foreign import pendingCount :: Effect Int

-- | All messages sent so far, in call order.
foreign import sentMessages :: Effect (Array Foreign)

-- | Messages still waiting for a response, in call order.
foreign import pendingMessages :: Effect (Array Foreign)

-- | Resolve the still-open send with the given index. Returns false when it was
-- | already resolved (or never existed).
foreign import resolveSend :: Int -> Foreign -> Effect Boolean

-- | Resolve every open send with the same response.
foreign import resolveAllPending :: Foreign -> Effect Unit

-- | Whether `chrome.runtime.getContexts` reports an existing offscreen document.
foreign import setOffscreenContextsPresent :: Boolean -> Effect Unit

-- | Keys currently present in the stubbed `chrome.storage.session`.
foreign import sessionStoreKeys :: Effect (Array String)

-- | Whether a `chrome` global exists (used to check that the stub restores the
-- | previous global state).
foreign import chromePresent :: Effect Boolean

-- | Whether a `LanguageModel` global exists.
foreign import languageModelPresent :: Effect Boolean

-- | Number of `chrome.offscreen.createDocument` calls.
foreign import createdDocumentCount :: Effect Int

-- | Number of `chrome.offscreen.closeDocument` calls.
foreign import closedDocumentCount :: Effect Int
