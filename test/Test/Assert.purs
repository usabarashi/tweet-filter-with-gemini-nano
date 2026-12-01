-- | Shared assertions for the Node test suites.
module Test.Assert
  ( assert
  , assertEqual
  , assertLeft
  , failWith
  ) where

import Prelude

import Data.Either (Either(..))
import Effect (Effect)
import Effect.Console as Console
import Effect.Exception as Exception

assert :: String -> Boolean -> Effect Unit
assert label true = Console.log ("    PASS: " <> label)
assert label false = do
  Console.error ("    FAIL: " <> label)
  Exception.throw ("Test failed: " <> label)

assertEqual :: forall a. Eq a => Show a => String -> a -> a -> Effect Unit
assertEqual label expected actual =
  if expected == actual then
    assert label true
  else do
    Console.error
      ("      expected: " <> show expected <> "\n      actual:   " <> show actual)
    assert label false

assertLeft :: forall a. String -> Either String a -> Effect Unit
assertLeft label (Left _) = Console.log ("    PASS: " <> label <> " -> Left")
assertLeft label (Right _) = do
  Console.error ("    FAIL: " <> label <> " should be Left")
  Exception.throw ("Test failed: " <> label)

failWith :: String -> Effect Unit
failWith label = do
  Console.error ("    FAIL: " <> label)
  Exception.throw ("Test failed: " <> label)
