module Shared.Constants where

storageKeyFilterConfig :: String
storageKeyFilterConfig = "filterConfig"

-- | Tried in order.
tweetSelectors :: Array String
tweetSelectors =
  [ "article[data-testid=\"tweet\"]"
  , "div[data-testid=\"cellInnerDiv\"] article"
  , "article[role=\"article\"]"
  ]

placeholderClass :: String
placeholderClass = "tweet-filter-placeholder"

collapsedAttribute :: String
collapsedAttribute = "tweetFilterCollapsed"

batchSize :: Int
batchSize = 1

delayBetweenBatches :: Int
delayBetweenBatches = 100

maxQueueSize :: Int
maxQueueSize = 50
