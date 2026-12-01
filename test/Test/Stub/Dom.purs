-- | Minimal fake DOM used by the content script trace replay (see Dom.js).
module Test.Stub.Dom
  ( newElement
  , install
  , uninstall
  , documentPresent
  ) where

import Prelude

import Effect (Effect)
import FFI.WebApi (Element)

-- | A detached-but-connected fake element.
foreign import newElement :: Effect Element

foreign import install :: Effect Unit

-- | No-op when the stub was never installed.
foreign import uninstall :: Effect Unit

foreign import documentPresent :: Effect Boolean
