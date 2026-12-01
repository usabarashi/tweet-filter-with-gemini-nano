module Shared.Logger where

import Prelude

import Effect (Effect)
import Effect.Console as Console
import Effect.Ref (Ref)
import Effect.Ref as Ref
import Shared.Storage as Storage
import Effect.Aff (launchAff_)
import Effect.Class (liftEffect)

type LoggerState =
  { showLogs :: Boolean
  }

-- | For contexts where chrome.storage is unavailable (e.g. offscreen documents).
newSimpleLogger :: Boolean -> Effect (Ref LoggerState)
newSimpleLogger showLogs = Ref.new { showLogs }

-- | Requires chrome.storage access (service worker, content script, options page).
newLogger :: Effect (Ref LoggerState)
newLogger = do
  result <- newLoggerWithCleanup
  pure result.loggerRef

-- | For content scripts, where the lifecycle is not Chrome-managed.
newLoggerWithCleanup :: Effect { loggerRef :: Ref LoggerState, loggerCleanup :: Effect Unit }
newLoggerWithCleanup = do
  ref <- Ref.new { showLogs: false }
  launchAff_ do
    config <- Storage.getFilterConfig
    liftEffect $ Ref.modify_ (_ { showLogs = config.showStatistics }) ref
  cleanup <- Storage.onFilterConfigChange \newConfig ->
    Ref.modify_ (_ { showLogs = newConfig.showStatistics }) ref
  pure { loggerRef: ref, loggerCleanup: cleanup }

log :: Ref LoggerState -> String -> Effect Unit
log ref msg = do
  state <- Ref.read ref
  when state.showLogs $ Console.log msg

warn :: Ref LoggerState -> String -> Effect Unit
warn ref msg = do
  state <- Ref.read ref
  when state.showLogs $ Console.warn msg

logError :: Ref LoggerState -> String -> Effect Unit
logError _ msg = Console.error msg
