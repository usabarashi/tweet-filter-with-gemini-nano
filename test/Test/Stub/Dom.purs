-- | Minimal fake DOM used by the content script trace replay (see Dom.js).
module Test.Stub.Dom
  ( newElement
  , install
  , uninstall
  , documentPresent
  , createdElementCount
  ) where

import Prelude

import Effect (Effect)
import FFI.WebApi (Element)

-- | Create a detached-but-connected fake element.
foreign import newElement :: Effect Element

-- | Install a fake `document` (createElement returns fake elements).
foreign import install :: Effect Unit

-- | Remove the fake `document` (no-op when the stub was never installed).
foreign import uninstall :: Effect Unit

-- | Whether a `document` global exists.
foreign import documentPresent :: Effect Boolean

-- | Number of elements created through the fake `document`.
foreign import createdElementCount :: Effect Int
