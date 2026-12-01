-- | TLA+ model-checking traces replayed against production code.
-- |
-- | The counterexample traces recorded in `modeling/TweetFilter.cfg` are turned
-- | into data (`XxxTrace` below) and executed step by step through the real
-- | modules. Only the browser boundary (`chrome.*`, `document`, `LanguageModel`)
-- | is faked, by `Test.Stub.Chrome` / `Test.Stub.Dom`.
-- |
-- | Mapping between model actions and production entry points:
-- |
-- |   TLA+ action                          production entry point
-- |   ----------------------------------   ---------------------------------------------------
-- |   SendInitRequest                      Shared.Messaging.Client / Content.Main
-- |   BgHandleInitRequest                  Background.Main.messageListener
-- |                                          -> Background.MessageHandler.handleInitRequest
-- |                                          -> Background.OffscreenManager.sendToOffscreen
-- |   DiscoverTweet                        Content.TweetFilter.processTweet
-- |   SendEvaluateRequest                  Content.TweetFilter.evaluateTweet
-- |                                          -> Shared.Messaging.Client.evaluateTweet
-- |   ConfigChange                         Content.Main.decideTransition + Content.Main.applyTransition
-- |                                        Background.Main.onConfigChange
-- |   BgHandleEvaluateRequest_CacheHit     Background.MessageHandler.handleEvaluateRequest
-- |   BgHandleEvaluateRequest_CacheMiss    Background.MessageHandler.handleEvaluateRequest
-- |   BgForwardEvaluateResponse            Background.CacheManager.set
-- |   OffscreenEnqueueEvaluation           Offscreen.EvaluationQueue.enqueue
-- |   OffscreenHandleReinit                Offscreen.Main.handleReinitRequest
-- |                                          -> Offscreen.EvaluationQueue.clear
-- |
-- | Every assertion is about observable production behaviour. Counterexample
-- | witnesses (traces whose violation still reproduces) are labelled `KNOWN-BUG
-- | WITNESS` and carry the expectation that has to be inverted once fixed.
module Test.TraceReplay (main) where

import Prelude

import Background.CacheManager as Cache
import Background.Main as BackgroundMain
import Background.MessageHandler as Handler
import Background.OffscreenManager as Offscreen
import Content.Main as ContentMain
import Content.TweetFilter as TweetFilter
import Content.TweetObserver as TweetObserver
import Data.Array as Array
import Data.Either (Either(..), isLeft, isRight)
import Data.Foldable (for_)
import Data.Int (toNumber)
import Data.Maybe (Maybe(..), fromMaybe, isNothing)
import Data.String (Pattern(..))
import Data.String as String
import Data.Nullable (toMaybe)
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.AVar as EAVar
import Effect.Aff (Aff, Fiber, Milliseconds(..), delay, error, finally, forkAff, joinFiber, killFiber, throwError, try)
import Effect.Aff.AVar (AVar)
import Effect.Aff.AVar as AVar
import Effect.Class (liftEffect)
import Effect.Console as Console
import Effect.Exception (Error)
import Effect.Ref as Ref
import FFI.Chrome.Runtime as Runtime
import FFI.WebApi as WebApi
import Foreign (Foreign, unsafeToForeign)
import Foreign.Object as Object
import Offscreen.EvaluationQueue as Queue
import Offscreen.Main as OffscreenMain
import Offscreen.SessionManager as SessionManager
import Shared.Constants as Constants
import Shared.Logger as Logger
import Shared.Messaging.Types as Types
import Shared.Types.Storage (FilterConfig, OutputLanguage(..), SessionType(..))
import Shared.Types.Tweet (RepostInfo(..), TweetData)
import Test.Assert (assert, assertEqual, failWith)
import Test.Stub.Chrome as StubChrome
import Test.Stub.Dom as StubDom

-----------------------------------------------------------------------------
-- | Replay driver
-----------------------------------------------------------------------------

-- | A single step of a counterexample trace: the TLA+ action name from the model
-- | checker output plus the action the interpreter has to perform.
type Step a = { tla :: String, action :: a }

replay :: forall a. String -> Array (Step a) -> (a -> Aff String) -> Aff Unit
replay title steps handle = do
  liftEffect $ Console.log ("    trace: " <> title)
  for_ (Array.mapWithIndex Tuple steps) runStep
  where
  runStep (Tuple index step) = do
    observation <- handle step.action
    liftEffect $ Console.log
      ( "      #" <> show (index + 1) <> " " <> step.tla
          <> "\n         => " <> observation
      )

-- | Poll a predicate. Node has no fake timers here, so bounded polling keeps the
-- | replay deterministic without arbitrary long sleeps.
waitFor :: Int -> Aff Boolean -> Aff Boolean
waitFor attempts check
  | attempts <= 0 = check
  | otherwise = do
      ok <- check
      if ok then pure true
      else do
        delay (Milliseconds 5.0)
        waitFor (attempts - 1) check

assertEventually :: String -> Aff Boolean -> Aff Unit
assertEventually label check = do
  ok <- waitFor 400 check
  liftEffect $ assert label ok

-- | Fail loudly instead of hanging when a replay step waits forever.
withTimeout :: Int -> String -> Aff Unit -> Aff Unit
withTimeout ms label action = do
  gate <- AVar.empty
  actionFiber <- forkAff do
    outcome <- try action
    void $ AVar.tryPut outcome gate
  timerFiber <- forkAff do
    delay (Milliseconds (toNumber ms))
    void $ AVar.tryPut (Left (error ("replay timed out: " <> label))) gate
  outcome <- AVar.take gate
  -- Neither loser may outlive the scenario: the 15s timer is always killed, and a
  -- parked action is interrupted when the timer wins.
  _ <- try $ killFiber (error ("replay timer cancelled: " <> label)) timerFiber
  case outcome of
    Left err -> do
      _ <- try $ killFiber err actionFiber
      throwError err
    Right _ -> pure unit

-- | Response used to settle held sends during scenario teardown.
teardownResponse :: Foreign
teardownResponse = Types.encodeMessage $ Types.ErrorMessage
  { requestId: ""
  , timestamp: 0.0
  , error: "test teardown"
  , originalRequestId: Nothing
  }

-- | Settle everything the scenario left in flight and wait until the transport is
-- | quiet. This is a transport barrier only: it says nothing about handlers having
-- | finished, so scenario finishers wait for their own handler-level completion
-- | signal before this runs.
drainTransport :: Aff Unit
drainTransport = go 3
  where
  go attempt = do
    liftEffect $ StubChrome.resolveAllPending teardownResponse
    quiet <- waitFor 100 do
      open <- liftEffect StubChrome.pendingCount
      pure (open == 0)
    when (not quiet && attempt > 1) $ go (attempt - 1)

-- | Run a bounded wait in a finisher without letting it fail the scenario.
awaitBounded :: Aff Boolean -> Aff Unit
awaitBounded check = void $ waitFor 200 check

-- | Join a worker fiber, killing it if it does not finish within 500ms. Used by the
-- | finisher of the queue scenario so no worker is left parked on a test AVar.
joinOrKill :: String -> Fiber Unit -> Aff Unit
joinOrKill label fiber = do
  gate <- AVar.empty
  _ <- forkAff do
    outcome <- try (joinFiber fiber)
    void $ AVar.tryPut outcome gate
  timer <- forkAff do
    delay (Milliseconds 500.0)
    void $ AVar.tryPut (Left (error ("join timed out: " <> label))) gate
  outcome <- AVar.take gate
  _ <- try $ killFiber (error "join timer cancelled") timer
  case outcome of
    Left _ -> void $ try $ killFiber (error ("scenario teardown: " <> label)) fiber
    Right _ -> pure unit

-- |
-- | Ordering: setup -> body (with timeout) -> cleanup -> teardown.
-- | Cleanup settles held sends first (a handler cannot reach completion while its
-- | reply is withheld), then waits for the scenario's handler-level completion
-- | signal, then settles the transport again. Each step is attempted independently
-- | and bounded; teardown is an unconditional finalizer.
-- |
-- | Error policy: every cleanup failure is logged. The caller receives the body
-- | error when the body failed, otherwise the first cleanup error.
scenarioWith :: String -> Aff Unit -> Aff Unit -> Aff Unit -> Aff Unit -> Aff Unit
scenarioWith title setup completion teardown body =
  finally teardown do
    setup
    bodyResult <- try (scenario title body)
    completionResult <- try do
      liftEffect $ StubChrome.resolveAllPending teardownResponse
      completion
    drainResult <- try drainTransport
    let cleanupErrors = Array.catMaybes [ errorOf completionResult, errorOf drainResult ]
    for_ cleanupErrors (logCleanupFailure title)
    case bodyResult, Array.head cleanupErrors of
      Right _, Nothing -> pure unit
      Right _, Just firstCleanupErr -> throwError firstCleanupErr
      Left bodyErr, _ -> throwError bodyErr

-- | Log without throwing, so a second cleanup failure is not dropped and the body
-- | error can still be rethrown by the caller.
logCleanupFailure :: String -> Error -> Aff Unit
logCleanupFailure title err = liftEffect $ Console.error
  ("  [CLEANUP FAIL] " <> title <> ": " <> firstLineOf (show err))

-- | First line of a rendered error, so logs stay one line per failure.
firstLineOf :: String -> String
firstLineOf = fromMaybe "" <<< Array.head <<< String.split (Pattern "\n")

errorOf :: forall a. Either Error a -> Maybe Error
errorOf (Left err) = Just err
errorOf (Right _) = Nothing

scenario :: String -> Aff Unit -> Aff Unit
scenario title action = do
  liftEffect do
    Console.log ""
    Console.log ("  [" <> title <> "]")
  result <- try (withTimeout 15000 title action)
  case result of
    Right _ -> pure unit
    Left err -> do
      liftEffect $ Console.error ("  [FAIL] " <> title <> ": " <> firstLineOf (show err))
      throwError err

-----------------------------------------------------------------------------
-- | Scenario 1: BgFibersBounded - unbounded Background handler fibers
-----------------------------------------------------------------------------

-- | Model trace (modeling/TweetFilter.cfg):
-- |
-- |   SendInitRequest -> BgHandle -> SendInitRequest -> BgHandle -> ...
-- |
-- | Model claim: unlimited InitRequests create unbounded Aff fibers in Background
-- | (MaxInFlight = 2 in TweetFilter.cfg).
-- |
-- | Production: `Background.Main.messageListener` launches one fiber per message
-- | and `Background.MessageHandler.handleInitRequest` awaits
-- | `Background.OffscreenManager.sendToOffscreen` (an Aff over
-- | `chrome.runtime.sendMessage`) before the fiber can return. Reading that path,
-- | nothing caps the number of in-flight requests.
-- |
-- | What is counted: unresolved `chrome.runtime.sendMessage` calls. Each one
-- | corresponds to exactly one live handler fiber, because the fiber cannot finish
-- | before its own send resolves, and the send is only issued from inside that
-- | fiber. The replay witnesses that 3 sends are pending simultaneously, exceeding
-- | the model bound (MaxInFlight = 2). It does not attempt to witness unbounded
-- | growth.
data InitRequestAction = SendInitRequest

initRequestTrace :: Array (Step InitRequestAction)
initRequestTrace =
  [ { tla: "SendInitRequest #1 -> BgHandleInitRequest", action: SendInitRequest }
  , { tla: "SendInitRequest #2 -> BgHandleInitRequest", action: SendInitRequest }
  , { tla: "SendInitRequest #3 -> BgHandleInitRequest", action: SendInitRequest }
  ]

scenarioBgFibers :: Aff Unit
scenarioBgFibers = do
  -- One counter per listener invocation: 0 = handler has not called sendResponse
  -- yet, 1 = it did. This observes each handler reaching its response step without
  -- claiming anything about fiber termination.
  callbacksRef <- liftEffect $ Ref.new ([] :: Array Int)
  let
    completion = do
      liftEffect $ StubChrome.resolveAllPending teardownResponse
      awaitBounded do
        callbacks <- liftEffect $ Ref.read callbacksRef
        pure (not (Array.null callbacks) && Array.all (_ == 1) callbacks)
  scenarioWith
    "BgFibersBounded: InitRequest flood"
    (liftEffect (StubChrome.install *> StubChrome.setOffscreenContextsPresent true))
    completion
    (liftEffect StubChrome.uninstall)
    do
      logger <- liftEffect $ Logger.newSimpleLogger false
      cache <- Cache.new logger
      offscreen <- Offscreen.new logger
      depsVar <- liftEffect EAVar.empty
      AVar.put { cache, offscreen, logger } depsVar

      replay
        "SendInitRequest x3 -> BgHandleInitRequest x3 (offscreen transport held)"
        initRequestTrace
        ( \SendInitRequest -> do
            before <- liftEffect StubChrome.sendCount
            slot <- liftEffect $ Ref.modify'
              (\counts -> { state: Array.snoc counts 0, value: Array.length counts })
              callbacksRef
            liftEffect $ void $ BackgroundMain.messageListener logger depsVar
              ( Types.encodeMessage $ Types.InitRequest
                  { requestId: "", timestamp: 0.0
                  , config: { prompt: "filter", outputLanguage: En }
                  }
              )
              (unsafeToForeign (Object.empty :: Object.Object Foreign))
              (\_ -> Ref.modify_
                (\counts -> fromMaybe counts (Array.modifyAt slot (_ + 1) counts))
                callbacksRef
              )
            assertEventually "message forwarded to offscreen" do
              after <- liftEffect StubChrome.sendCount
              pure (after == before + 1)
            pending <- liftEffect StubChrome.pendingCount
            pure ("offscreen sends awaiting a response = " <> show pending)
        )

      pending <- liftEffect StubChrome.pendingCount
      heldCallbacks <- liftEffect $ Ref.read callbacksRef
      liftEffect do
        assert
          ( show pending <> " sends are pending, exceeding model MaxInFlight = 2"
          )
          (pending > 2)
        assert
          ("all 3 InitRequests are still unanswered: " <> show pending <> " pending sends")
          (pending == 3)
        assertEqual
          "no handler responded while the sends are held"
          [ 0, 0, 0 ]
          heldCallbacks

      -- Release the transport so the scenario leaves no blocked fiber behind.
      liftEffect $ StubChrome.resolveAllPending $ Types.encodeMessage
        ( Types.InitResponse
            { requestId: "", timestamp: 0.0, success: false
            , sessionStatus: { isMultimodal: false, sessionType: Nothing }
            , error: Nothing
            }
        )
      assertEventually "all three offscreen sends were resolved" do
        n <- liftEffect StubChrome.pendingCount
        pure (n == 0)
      -- Per-invocation callbacks: [1,1,1] means each of the three handlers reached
      -- its own sendResponse call. No claim is made about the fibers terminating.
      assertEventually "each handler reached its response step" do
        callbacks <- liftEffect $ Ref.read callbacksRef
        pure (callbacks == [ 1, 1, 1 ])
      pure unit

-----------------------------------------------------------------------------
-- | Scenario 2: ChannelsBounded - rapid config changes / reinit flood
-----------------------------------------------------------------------------

-- | Model trace (modeling/TweetFilter.cfg):
-- |
-- |   ConfigChange -> Reinit -> ConfigChange -> Reinit -> ConfigChange -> Reinit
-- |
-- | Model claim: rapid config changes accumulate responses in `offscreenToBg`
-- | because `onConfigChange` starts a new reinit without waiting for the previous
-- | one (models an older revision of `Background.Main.onConfigChange`).
-- |
-- | Production: `onConfigChange` serializes reinits through
-- | `configChangeInProgressRef` and keeps only the newest pending config in
-- | `pendingConfigRef`. The replay shows the trace no longer reproduces: at most
-- | one reinit is in flight and intermediate configs are coalesced away (the
-- | latest config wins).
data ConfigFloodAction
  = ChangeConfig String
  | DeliverReinitResponse

configFloodTrace :: Array (Step ConfigFloodAction)
configFloodTrace =
  [ { tla: "ConfigChange(enabled, prompt=a) -> ReinitRequest", action: ChangeConfig "a" }
  , { tla: "ConfigChange(enabled, prompt=b) [reinit still in flight]", action: ChangeConfig "b" }
  , { tla: "ConfigChange(enabled, prompt=c) [reinit still in flight]", action: ChangeConfig "c" }
  , { tla: "InitResponse(source=config) -> BgConsumeReinitResponse", action: DeliverReinitResponse }
  ]

enabledConfig :: String -> FilterConfig
enabledConfig prompt = { enabled: true, prompt, showStatistics: false, outputLanguage: En }

reinitPromptOf :: Foreign -> Maybe String
reinitPromptOf raw = case Types.decodeMessage raw of
  Right (Types.ReinitRequest r) -> Just r.config.prompt
  _ -> Nothing

scenarioConfigFlood :: Aff Unit
scenarioConfigFlood = do
  inProgressRef <- liftEffect $ Ref.new false
  pendingConfigRef <- liftEffect $ Ref.new (Nothing :: Maybe FilterConfig)
  let
    -- Completion signal owned by the production worker: the config-change drain
    -- flag, the pending slot, and the transport must all be idle.
    completion = do
      liftEffect $ StubChrome.resolveAllPending teardownResponse
      awaitBounded do
        inProgress <- liftEffect $ Ref.read inProgressRef
        queued <- liftEffect $ Ref.read pendingConfigRef
        open <- liftEffect StubChrome.pendingCount
        pure (not inProgress && isNothing queued && open == 0)
  scenarioWith
    "ChannelsBounded: config-change flood"
    (liftEffect (StubChrome.install *> StubChrome.setOffscreenContextsPresent true))
    completion
    (liftEffect StubChrome.uninstall)
    do
      logger <- liftEffect $ Logger.newSimpleLogger false
      cache <- Cache.new logger
      offscreen <- Offscreen.new logger
      depsVar <- liftEffect EAVar.empty
      AVar.put { cache, offscreen, logger } depsVar

      replay
        "ConfigChange a -> b -> c while the first reinit response is held"
        configFloodTrace
        ( case _ of
            ChangeConfig prompt -> do
              sentBefore <- liftEffect StubChrome.sendCount
              liftEffect $ BackgroundMain.onConfigChange
                inProgressRef pendingConfigRef logger depsVar (enabledConfig prompt)
              if sentBefore == 0 then do
                -- The first change has to reach the offscreen transport.
                assertEventually "first reinit in flight" do
                  inProgress <- liftEffect $ Ref.read inProgressRef
                  pending <- liftEffect StubChrome.pendingCount
                  pure (inProgress && pending == 1)
                sent <- liftEffect StubChrome.sendCount
                pure ("first reinit in flight, sends = " <> show sent)
              else do
                -- The handler stores the newer config and returns immediately; the
                -- worker is still busy, so nothing new may be sent.
                inProgress <- liftEffect $ Ref.read inProgressRef
                queued <- liftEffect $ Ref.read pendingConfigRef
                sent <- liftEffect StubChrome.sendCount
                pending <- liftEffect StubChrome.pendingCount
                liftEffect do
                  assert "config-change worker still busy" inProgress
                  assertEqual "newest config kept as pending (not sent)" (Just (enabledConfig prompt)) queued
                  assertEqual "no extra reinit started while busy" sentBefore sent
                  assert
                    ("at most one reinit in flight after prompt=" <> prompt)
                    (pending <= 1)
                pure
                  ( "coalesced: in flight = " <> show pending <> ", pending config = «"
                      <> prompt <> "»"
                  )

            DeliverReinitResponse -> do
              assertEventually "first reinit was sent" do
                sent <- liftEffect StubChrome.sendCount
                pure (sent >= 1)
              resolved <- liftEffect $ StubChrome.resolveSend 0 $ Types.encodeMessage
                ( Types.InitResponse
                    { requestId: "r-reinit-1", timestamp: 0.0, success: true
                    , sessionStatus: { isMultimodal: false, sessionType: Just TextOnly }
                    , error: Nothing
                    }
                )
              liftEffect $ assert "held reinit response delivered" resolved
              -- The deferred config is consumed by a single follow-up send. Full
              -- quiescence is only observable after that send is answered, which the
              -- assertion block after this replay does.
              assertEventually "deferred config produced exactly one follow-up send" do
                sent <- liftEffect StubChrome.sendCount
                pure (sent == 2)
              queued <- liftEffect $ Ref.read pendingConfigRef
              liftEffect $ assert "pending config was consumed by the follow-up" (isNothing queued)
              sentMessages <- liftEffect StubChrome.sentMessages
              let prompts = Array.mapMaybe reinitPromptOf sentMessages
              liftEffect do
                assert
                  ("three rapid changes produced one follow-up, not two (sends = "
                      <> show (Array.length sentMessages) <> ")"
                  )
                  (Array.length sentMessages == 2)
                assertEqual
                  "follow-up reinit uses the latest config (prompt=c)"
                  (Just "c")
                  (Array.last prompts)
              pure ("reinit prompts = " <> show prompts)
        )

      -- Completion boundary: once the follow-up response is answered the worker has
      -- nothing left to do, so "no third send" is a claim about the finished run and
      -- not about a quiet window.
      secondResolved <- liftEffect $ StubChrome.resolveSend 1 $ Types.encodeMessage
        ( Types.InitResponse
            { requestId: "r-reinit-2", timestamp: 0.0, success: true
            , sessionStatus: { isMultimodal: false, sessionType: Just TextOnly }
            , error: Nothing
            }
        )
      liftEffect $ assert "follow-up reinit response delivered" secondResolved
      assertEventually "config-change worker idle" do
        inProgress <- liftEffect $ Ref.read inProgressRef
        queued <- liftEffect $ Ref.read pendingConfigRef
        openSends <- liftEffect StubChrome.pendingCount
        pure (not inProgress && isNothing queued && openSends == 0)
      sentAfter <- liftEffect StubChrome.sendCount
      liftEffect $ assertEqual "exactly two reinits after the worker went idle" 2 sentAfter

-----------------------------------------------------------------------------
-- | Scenario 3: NoOrphanedMessagesOnDisable - in-flight evaluate survives disable
-----------------------------------------------------------------------------

-- | Model trace (modeling/TweetFilter.cfg):
-- |
-- |   DiscoverTweet -> SendEvaluateRequest -> ConfigChange(disabled)
-- |
-- | Model claim: an EvaluateRequest stays in flight after filtering is disabled,
-- | and its response is still processed.
-- |
-- | Production: `Content.Main.applyTransition DisableAction` tears down the
-- | observer and bumps `Content.TweetFilter`'s generation, but the pending
-- | `Client.evaluateTweet` call is not cancelled and `TweetFilter.evaluateTweet`
-- | applies the response to the DOM before the loop re-checks the generation.
data DisableAction
  = DiscoverTweet
  | AwaitEvaluateRequest
  | DisableFiltering
  | DeliverEvaluateResponse

disableTrace :: Array (Step DisableAction)
disableTrace =
  [ { tla: "DiscoverTweet(t1)", action: DiscoverTweet }
  , { tla: "SendEvaluateRequest(t1) -> contentToBg", action: AwaitEvaluateRequest }
  , { tla: "ConfigChange(enabled := FALSE) -> ConfigChange(disabled)", action: DisableFiltering }
  , { tla: "BGFwdEvaluateResponse -> content (late)", action: DeliverEvaluateResponse }
  ]

scenarioDisable :: Aff Unit
scenarioDisable = do
  element <- liftEffect StubDom.newElement
  let
    -- Completion signal: the transport is settled and the same element carries the
    -- collapsed marker, i.e. the content handler ran to its DOM step.
    completion = do
      liftEffect $ StubChrome.resolveAllPending teardownResponse
      awaitBounded do
        open <- liftEffect StubChrome.pendingCount
        collapsed <- liftEffect $ WebApi.getDataset element Constants.collapsedAttribute
        pure (open == 0 && toMaybe collapsed == Just "true")
  scenarioWith
    "NoOrphanedMessagesOnDisable: disable while an evaluation is in flight"
    ( liftEffect
        ( StubChrome.install
            *> StubChrome.setOffscreenContextsPresent true
            *> StubDom.install
        )
    )
    completion
    (liftEffect (StubDom.uninstall *> StubChrome.uninstall))
    do
      logger <- liftEffect $ Logger.newSimpleLogger false
      filterRef <- liftEffect $ TweetFilter.new logger
      observerRef <- liftEffect $ TweetObserver.new logger
      urlWatchActiveRef <- liftEffect $ Ref.new false
      intervalIdRef <- liftEffect $ Ref.new (Nothing :: Maybe Int)
      popstateCleanupRef <- liftEffect $ Ref.new (pure unit :: Effect Unit)
      restartTimeoutRef <- liftEffect $ Ref.new (Nothing :: Maybe Int)
      retryTimerRef <- liftEffect $ Ref.new (Nothing :: Maybe Int)
      configRef <- liftEffect $ Ref.new (enabledConfig "filter")
      initInProgressRef <- liftEffect $ Ref.new false
      configChangeCleanupRef <- liftEffect $ Ref.new (pure unit :: Effect Unit)
      loggerCleanupRef <- liftEffect $ Ref.new (pure unit :: Effect Unit)
      activeRuntimeRef <- liftEffect $ Ref.new $ Just
        { filterRef
        , observerRef
        , processTweet: TweetFilter.processTweet filterRef
        , urlWatchActiveRef
        , intervalIdRef
        , popstateCleanupRef
        , restartTimeoutRef
        }
      let
        state =
          { loggerRef: logger
          , retryTimerRef
          , configRef
          , activeRuntimeRef
          , initInProgressRef
          , configChangeCleanupRef
          , loggerCleanupRef
          }
        tweet :: TweetData
        tweet =
          { id: "t1"
          , element
          , textContent: "a tweet about model checking"
          , author: Nothing
          , media: Nothing
          , quotedTweet: Nothing
          , repostInfo: NotRepost
          }
        disabledConfig = { enabled: false, prompt: "filter", showStatistics: false, outputLanguage: En }
  
      replay
        "DiscoverTweet -> SendEvaluateRequest -> ConfigChange(disabled) -> late response"
        disableTrace
        ( case _ of
            DiscoverTweet -> do
              liftEffect $ TweetFilter.processTweet filterRef tweet
              pure "tweet enqueued through Content.TweetFilter.processTweet"
  
            AwaitEvaluateRequest -> do
              assertEventually "EVALUATE_REQUEST reached the transport" do
                pending <- liftEffect StubChrome.pendingCount
                pure (pending == 1)
              pure "1 EvaluateRequest in flight (contentToBg)"
  
            DisableFiltering -> do
              let action = ContentMain.decideTransition (enabledConfig "filter") disabledConfig
              liftEffect $ assert
                "decideTransition(Enabled, Disabled) = DisableAction"
                (action == ContentMain.DisableAction)
              liftEffect $ ContentMain.applyTransition state action disabledConfig
              stale <- liftEffect $ TweetFilter.isStaleGeneration filterRef 0
              pending <- liftEffect $ StubChrome.pendingCount
              liftEffect do
                assert "disable bumped the content generation (cancel signal)" stale
                assert
                  "disable did not drain the in-flight EvaluateRequest"
                  (pending == 1)
              pure ("in flight after disable = " <> show pending)
  
            DeliverEvaluateResponse -> do
              -- Baseline for the witness: after disable and before the late reply, the
              -- same tweet must still be uncollapsed.
              baseline <- liftEffect $ WebApi.getDataset element Constants.collapsedAttribute
              liftEffect $ assertEqual
                "tweet is not collapsed after disable, before the late reply"
                (Nothing :: Maybe String)
                (toMaybe baseline)
              resolved <- liftEffect $ StubChrome.resolveSend 0 $ Types.encodeMessage
                ( Types.EvaluateResponse
                    { requestId: "r-eval-1"
                    , timestamp: 0.0
                    , tweetId: tweet.id
                    , shouldShow: false
                    , cacheHit: false
                    , evaluationTime: 3.0
                    , error: Nothing
                    }
                )
              liftEffect $ assert "late EvaluateResponse delivered" resolved
              assertEventually "late response reached the DOM after disable" do
                collapsed <- liftEffect $ WebApi.getDataset element Constants.collapsedAttribute
                pure (toMaybe collapsed == Just "true")
              pure "KNOWN-BUG WITNESS: stale response collapsed the tweet after filtering was disabled"
        )
  
      -- KNOWN-BUG WITNESS: invert when the content script ignores responses whose
      -- generation is stale (i.e. when the model's NoOrphanedMessagesOnDisable
      -- invariant is restored in production).
      collapsed <- liftEffect $ WebApi.getDataset element Constants.collapsedAttribute
      liftEffect $ assertEqual
        "KNOWN-BUG WITNESS: tweet is collapsed even though filtering is disabled"
        (Just "true")
        (toMaybe collapsed)

-----------------------------------------------------------------------------
-- | Scenario 4: OffscreenHandleReinit - queue clear drops pending evaluations
-----------------------------------------------------------------------------

-- | Model trace (modeling/TweetFilter.cfg / TweetFilter.tla):
-- |
-- |   OffscreenEnqueueEvaluation(t1) -> OffscreenEnqueueEvaluation(t2)
-- |     -> OffscreenHandleReinit -> OffscreenCompleteEvaluation(t1)
-- |
-- | Model claim: `OffscreenHandleReinit` clears the queue and bumps the
-- | generation, but the in-flight evaluation keeps running with the old cloned
-- | session, and the replacement lock only affects newly enqueued work.
-- |
-- | Production: `Offscreen.Main.handleReinitRequest` -> `Queue.clear` swaps the
-- | lock and increments the generation; `Queue.enqueue` compares the generation
-- | it snapshot and reports `DroppedByClear` for waiters that lost the race.
-- |
-- | `OffscreenEnqueueEvaluation(t3)` is replayed while t1 is still in flight
-- | instead of after `OffscreenCompleteEvaluation(t1)`. That interleaving is
-- | allowed by the model (`OffscreenEnqueueEvaluation` only needs
-- | `Len(evalQueue) < MaxQueueLen`) and it makes the new lock observable without
-- | any timing assumption: t3 completes although t1 still holds the old lock.
data ReinitAction
  = EnqueueEvaluation String
  | ReinitRequest
  | ReleaseInFlightEvaluation

reinitTrace :: Array (Step ReinitAction)
reinitTrace =
  [ { tla: "OffscreenEnqueueEvaluation(t1) [evaluation in progress]", action: EnqueueEvaluation "t1" }
  , { tla: "OffscreenEnqueueEvaluation(t2) [queued while t1 holds the lock]", action: EnqueueEvaluation "t2" }
  , { tla: "OffscreenHandleReinit (evalQueue' = <<>>, evalQueueGen' + 1)", action: ReinitRequest }
  , { tla: "OffscreenEnqueueEvaluation(t3) [new lock, t1 still in flight]", action: EnqueueEvaluation "t3" }
  , { tla: "OffscreenCompleteEvaluation(t1) [old clone keeps running]", action: ReleaseInFlightEvaluation }
  ]

describeResult :: Queue.EnqueueResult String -> String
describeResult (Queue.Enqueued value) = "Enqueued(" <> value <> ")"
describeResult Queue.DroppedByClear = "DroppedByClear"

isEnqueued :: String -> Queue.EnqueueResult String -> Boolean
isEnqueued expected (Queue.Enqueued value) = value == expected
isEnqueued _ Queue.DroppedByClear = false

scenarioOffscreenReinit :: Aff Unit
scenarioOffscreenReinit = do
  -- The gate is a test-only latch on the in-flight evaluation and workersRef keeps
  -- every worker fiber, so an aborted scenario can release and join them.
  gate <- AVar.empty
  completedChannel :: AVar (Tuple String (Queue.EnqueueResult String)) <- AVar.empty
  workersRef <- liftEffect $ Ref.new ([] :: Array (Fiber Unit))
  let
    completion = do
      void $ AVar.tryPut unit gate
      workers <- liftEffect $ Ref.read workersRef
      for_ workers \fiber -> do
        -- keep the result channel from blocking a worker that is putting
        void $ AVar.tryTake completedChannel
        joinOrKill "queue worker" fiber
  scenarioWith
    "OffscreenHandleReinit: clear drops pending evaluations only"
    (liftEffect StubChrome.install)
    completion
    (liftEffect StubChrome.uninstall)
    do
      logger <- liftEffect $ Logger.newSimpleLogger false
      queue <- Queue.new
      sessionRef <- liftEffect $ SessionManager.new logger
      let deps = { sessionRef, queue, logger }

      started <- AVar.empty
      t2BodyRan <- AVar.empty

      let
        startEvaluation tag action = do
          fiber <- forkAff do
            result <- Queue.enqueue queue action
            AVar.put (Tuple tag result) completedChannel
          liftEffect $ Ref.modify_ (_ <> [ fiber ]) workersRef
        awaitResults count = go count []
          where
          go remaining acc
            | remaining <= 0 = pure acc
            | otherwise = do
                entry <- AVar.take completedChannel
                go (remaining - 1) (Array.snoc acc entry)
        findResult tag results = Array.findMap
          (\(Tuple completedTag result) -> if completedTag == tag then Just result else Nothing)
          results

      replay
        "enqueue t1 (running), enqueue t2, reinit, enqueue t3 on the new lock, release t1"
        reinitTrace
        ( case _ of
            EnqueueEvaluation tag -> do
              if tag == "t1" then do
                startEvaluation "t1" do
                  AVar.put unit started
                  _ <- AVar.read gate
                  pure tag
                AVar.take started
                pure "t1 holds the evaluation lock (evaluation in progress)"
              else if tag == "t2" then do
                -- No timing assumption: whether t2 is blocked or not is decided by
                -- the later observations (t3 must complete while t1 is held, and t2
                -- must come back DroppedByClear without running its body).
                startEvaluation "t2" do
                  AVar.put unit t2BodyRan
                  pure tag
                pure "t2 submitted while t1 holds the lock"
              else do
                -- t3 is enqueued after the clear but before t1 releases the old lock,
                -- so completing now proves it is running on the replacement lock.
                startEvaluation tag (pure tag)
                results <- awaitResults 1
                case findResult tag results of
                  Just result -> do
                    liftEffect $ assert
                      ("evaluation enqueued after reinit ran on the new lock: " <> describeResult result)
                      (isEnqueued tag result)
                    pure
                      ( "t3 completed while t1 still holds the old lock: "
                          <> describeResult result
                      )
                  Nothing -> do
                    liftEffect $ failWith "post-reinit evaluation reported a result"
                    pure "missing result"

            ReinitRequest -> do
              response <- OffscreenMain.handleReinitRequest deps
                { requestId: "r-reinit"
                , timestamp: 0.0
                , config: { prompt: "new filter", outputLanguage: En }
                }
              let decoded = Types.decodeMessage response
              liftEffect $ assert
                "reinit is answered with an InitResponse (production handler)"
                ( case decoded of
                    Right (Types.InitResponse _) -> true
                    _ -> false
                )
              pure "evalQueue cleared, evalQueueGen incremented"

            ReleaseInFlightEvaluation -> do
              AVar.put unit gate
              results <- awaitResults 2
              t2BodyState <- liftEffect $ EAVar.status t2BodyRan
              case findResult "t1" results, findResult "t2" results of
                Just t1Result, Just t2Result -> do
                  liftEffect do
                    assert
                      ("in-flight evaluation still completes after reinit: " <> describeResult t1Result)
                      (isEnqueued "t1" t1Result)
                    assert
                      ("pending evaluation dropped by clear: " <> describeResult t2Result)
                      (case t2Result of
                          Queue.DroppedByClear -> true
                          _ -> false
                      )
                    assert
                      "dropped evaluation never ran its body"
                      (case t2BodyState of
                          EAVar.Empty -> true
                          _ -> false
                      )
                  pure ("t1 = " <> describeResult t1Result <> ", t2 = " <> describeResult t2Result)
                _, _ -> do
                  liftEffect $ failWith "both queued evaluations reported a result"
                  pure "missing result"
        )

-----------------------------------------------------------------------------
-- | Scenario 5: cache miss -> cache write -> cache hit
-----------------------------------------------------------------------------

-- | Model trace (modeling/TweetFilter.tla):
-- |
-- |   BgHandleEvaluateRequest_CacheMiss -> OffscreenEnqueueEvaluation
-- |     -> BgForwardEvaluateResponse (cache' = cache + {t1 -> FALSE})
-- |     -> BgHandleEvaluateRequest_CacheHit
-- |
-- | Production: `Background.MessageHandler.handleEvaluateRequest` consults
-- | `Background.CacheManager`, forwards on a miss, and stores the decision from
-- | `BgForwardEvaluateResponse`. The hit must be served without a second offscreen
-- | round trip.
data CacheAction = CacheMiss | CacheHit

cacheTrace :: Array (Step CacheAction)
cacheTrace =
  [ { tla: "BgHandleEvaluateRequest_CacheMiss(t) -> BgToOffscreen", action: CacheMiss }
  , { tla: "BgHandleEvaluateRequest_CacheHit(t)", action: CacheHit }
  ]

scenarioCache :: Aff Unit
scenarioCache = do
  let
    -- Both responses are consumed inside the body; the barrier here settles any
    -- reply left in flight and waits for the transport to be quiet.
    completion = do
      liftEffect $ StubChrome.resolveAllPending teardownResponse
      awaitBounded do
        open <- liftEffect StubChrome.pendingCount
        pure (open == 0)
  scenarioWith
    "cache miss -> BgForwardEvaluateResponse -> cache hit"
    (liftEffect (StubChrome.install *> StubChrome.setOffscreenContextsPresent true))
    completion
    (liftEffect StubChrome.uninstall)
    do
      logger <- liftEffect $ Logger.newSimpleLogger false
      cache <- Cache.new logger
      offscreen <- Offscreen.new logger
      let deps = { cache, offscreen, logger }
      let
        evaluateMessage =
          Types.encodeMessage $ Types.EvaluateRequest
            { requestId: "r-eval"
            , timestamp: 0.0
            , tweetId: "t-cache"
            , textContent: "content that should be filtered"
            , media: Nothing
            , quotedTweet: Nothing
            }
  
      replay
        "EvaluateRequest (miss) -> offscreen response -> EvaluateRequest (hit)"
        cacheTrace
        ( \action -> case action of
            CacheMiss -> do
              before <- liftEffect StubChrome.sendCount
              responseVar <- AVar.empty
              _ <- forkAff do
                response <- Handler.handleMessage deps evaluateMessage
                AVar.put response responseVar
              assertEventually "cache miss forwarded to offscreen" do
                sent <- liftEffect StubChrome.sendCount
                pure (sent == before + 1)
              resolved <- liftEffect $ StubChrome.resolveSend before $ Types.encodeMessage
                ( Types.EvaluateResponse
                    { requestId: "r-eval-offscreen"
                    , timestamp: 0.0
                    , tweetId: "t-cache"
                    , shouldShow: false
                    , cacheHit: false
                    , evaluationTime: 7.0
                    , error: Nothing
                    }
                )
              liftEffect $ assert "offscreen response delivered" resolved
              response <- AVar.take responseVar
              cached <- Cache.get cache "t-cache"
              liftEffect do
                assert
                  "miss response reports cacheHit=false and the model decision"
                  ( case Types.decodeMessage response of
                      Right (Types.EvaluateResponse r) ->
                        r.cacheHit == false && r.shouldShow == false
                      _ -> false
                  )
                assertEqual "BgForwardEvaluateResponse stored the decision" (Just false) cached
              pure "one offscreen round trip, decision cached"
  
            CacheHit -> do
              before <- liftEffect StubChrome.sendCount
              response <- Handler.handleMessage deps evaluateMessage
              after <- liftEffect StubChrome.sendCount
              liftEffect do
                assert
                  "hit response reports cacheHit=true with the cached decision"
                  ( case Types.decodeMessage response of
                      Right (Types.EvaluateResponse r) ->
                        r.cacheHit == true && r.shouldShow == false
                      _ -> false
                  )
                assertEqual
                  "cache hit served without another offscreen round trip"
                  before
                  after
              pure "served from cache"
      )

-----------------------------------------------------------------------------
-- | Entry point
-----------------------------------------------------------------------------

-- | Stub lifecycle: install twice, uninstall once, and confirm the previous global
-- | state is restored. In Node `document`, `chrome` and `LanguageModel` start
-- | absent, which is the case the capture logic has to get right.
checkStubLifecycle :: Aff Unit
checkStubLifecycle = do
  documentBefore <- liftEffect StubDom.documentPresent
  chromeBefore <- liftEffect StubChrome.chromePresent
  languageModelBefore <- liftEffect StubChrome.languageModelPresent
  liftEffect do
    StubDom.install
    StubDom.install
    StubChrome.install
    StubChrome.install
  documentDuring <- liftEffect StubDom.documentPresent
  chromeDuring <- liftEffect StubChrome.chromePresent
  liftEffect do
    StubDom.uninstall
    StubChrome.uninstall
  documentAfter <- liftEffect StubDom.documentPresent
  chromeAfter <- liftEffect StubChrome.chromePresent
  languageModelAfter <- liftEffect StubChrome.languageModelPresent
  liftEffect do
    assert "precondition: no document global before install" (not documentBefore)
    assert "precondition: no chrome global before install" (not chromeBefore)
    assert "precondition: no LanguageModel global before install" (not languageModelBefore)
    assert "document present while the DOM stub is installed" documentDuring
    assert "chrome present while the chrome stub is installed" chromeDuring
    assertEqual
      "document global restored after install, install, uninstall"
      documentBefore
      documentAfter
    assertEqual
      "chrome global restored after install, install, uninstall"
      chromeBefore
      chromeAfter
    assertEqual
      "LanguageModel global restored after install, install, uninstall"
      languageModelBefore
      languageModelAfter

-- | Regression for the teardown path: when the completion barrier fails while a
-- | send is still held, the held send must be settled, the globals restored, and
-- | the scenario reported as failed (not silently swallowed).
checkCleanupFailurePath :: Aff Unit
checkCleanupFailurePath = do
  liftEffect StubChrome.install
  _ <- forkAff do
    void $ Runtime.sendMessage $ unsafeToForeign
      (Object.singleton "type" (unsafeToForeign "TEST"))
  heldBefore <- liftEffect StubChrome.pendingCount
  outcome <- try $ scenarioWith
    "cleanup self-check (expected failure)"
    (pure unit)
    (throwError (error "forced completion failure"))
    (liftEffect StubChrome.uninstall)
    (pure unit)
  openAfter <- liftEffect StubChrome.pendingCount
  chromeAfter <- liftEffect StubChrome.chromePresent
  liftEffect do
    assertEqual "forced scenario held exactly one send" 1 heldBefore
    case outcome of
      Left err -> do
        assert
          "caller receives the completion error"
          (String.contains (Pattern "forced completion failure") (show err))
        assert
          "cleanup error is not replaced by a generic failure"
          (not (String.contains (Pattern "Unknown") (show err)))
      Right _ -> failWith "cleanup-only failure should reach the caller"
    assertEqual "held send settled by the cleanup path" 0 openAfter
    assert "globals restored despite the cleanup failure" (not chromeAfter)

-- | The body error must win over cleanup errors, and an aborted body must still
-- | settle its held send and restore globals (the scenario 4 timeout path uses the
-- | same teardown). The send fiber handle is kept, so "settled" means the fiber
-- | actually finished, not merely that the transport list is empty.
checkCleanupPrecedence :: Aff Unit
checkCleanupPrecedence = do
  liftEffect StubChrome.install
  sendFiber <- forkAff do
    void $ Runtime.sendMessage $ unsafeToForeign
      (Object.singleton "type" (unsafeToForeign "TEST"))
  heldBefore <- liftEffect StubChrome.pendingCount
  outcome <- try $ scenarioWith
    "cleanup precedence self-check (expected failure)"
    (pure unit)
    (throwError (error "cleanup boom"))
    (liftEffect StubChrome.uninstall)
    (throwError (error "body boom"))
  openAfter <- liftEffect StubChrome.pendingCount
  chromeAfter <- liftEffect StubChrome.chromePresent
  joinResult <- try $ withTimeout 1000 "cleanup send fiber" (void $ joinFiber sendFiber)
  liftEffect do
    assertEqual "the forked send was pending before the body failed" 1 heldBefore
    case outcome of
      Left err -> do
        let rendered = show err
        assert
          "caller receives the body error, not the cleanup error"
          (String.contains (Pattern "body boom") rendered)
      Right _ -> failWith "body failure should reach the caller"
    assert "the forked send fiber finished after teardown" (isRight joinResult)
    assertEqual "aborted scenario settled its held send" 0 openAfter
    assert "aborted scenario restored globals" (not chromeAfter)

main :: Aff Unit
main = do
  liftEffect do
    Console.log ""
    Console.log "  [TLA+ Trace Replay]"
    Console.log "    counterexample traces from modeling/TweetFilter.cfg run through production modules"
  checkStubLifecycle
  checkCleanupFailurePath
  checkCleanupPrecedence
  scenarioBgFibers
  scenarioConfigFlood
  scenarioDisable
  scenarioOffscreenReinit
  scenarioCache
  liftEffect do
    Console.log ""
    Console.log "    NOTE: MemoryBudgetRespected is not replayed."
    Console.log "      Production code has no runtime memory accounting, so there is no"
    Console.log "      observable to assert against; a test here would only restate the cost"
    Console.log "      weights assumed in modeling/TweetFilter.tla."
