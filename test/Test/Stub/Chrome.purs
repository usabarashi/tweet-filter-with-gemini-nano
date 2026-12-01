-- | Test-side stand-in for the `chrome.*` APIs (see Chrome.js).
-- |
-- | This is the only faked boundary in the TLA+ trace replay tests: production
-- | modules are imported and executed unmodified, and their observable effects on
-- | the browser API are asserted here.
module Test.Stub.Chrome
  ( install
  , uninstall
  , sendCount
  , pendingCount
  , sentMessages
  , resolveSend
  , resolveAllPending
  , setOffscreenContextsPresent
  , chromePresent
  , languageModelPresent
  , setLanguageModelAvailability
  , setHoldPrompts
  , releaseHeldPrompts
  , heldPromptCount
  ) where

import Prelude

import Effect (Effect)
import Foreign (Foreign)

-- | Also installs a `LanguageModel` stub that reports "unavailable", and clears all
-- | recorded state.
foreign import install :: Effect Unit

foreign import uninstall :: Effect Unit

foreign import sendCount :: Effect Int

foreign import pendingCount :: Effect Int

-- | Messages in call order.
foreign import sentMessages :: Effect (Array Foreign)

-- | Returns false when that send was already resolved or never existed.
foreign import resolveSend :: Int -> Foreign -> Effect Boolean

foreign import resolveAllPending :: Foreign -> Effect Unit

-- | Whether `chrome.runtime.getContexts` reports an existing offscreen document.
foreign import setOffscreenContextsPresent :: Boolean -> Effect Unit

-- | Used to check that the stub restores the previous global state.
foreign import chromePresent :: Effect Boolean

foreign import languageModelPresent :: Effect Boolean

-- | "available" makes session creation succeed; the default is "unavailable".
foreign import setLanguageModelAvailability :: String -> Effect Unit

-- | Keep prompt() promises pending so an evaluation can be held in flight.
foreign import setHoldPrompts :: Boolean -> Effect Unit

foreign import releaseHeldPrompts :: Effect Unit

foreign import heldPromptCount :: Effect Int
