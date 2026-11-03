-- | API-equivalent pricing. Rates are USD per million tokens, loaded from
--   config/pricing.json; a model id is matched by its longest configured prefix.
module Pricing
  ( Pricing, Rate(..), ModelPrice(..), loadPricing, priceEvent, pricingModels, matchModel
  ) where

import Data.Aeson
import Data.Aeson.Types (Parser, parseEither)
import Data.List (sortOn)
import Data.Ord (Down(..))
import Data.Text (Text)
import qualified Data.Text as T
import Types

data Rate = Rate
  { rInput, rOutput, rCacheRead, rCacheWrite5m, rCacheWrite1h :: !Double }

parseRate :: Object -> Parser Rate
parseRate o = do
  i  <- o .: "input"
  ou <- o .: "output"
  cr <- o .:? "cache_read" .!= (i * 0.1)
  w5 <- o .:? "cache_write_5m" .!= (i * 1.25)
  w1 <- o .:? "cache_write_1h" .!= (i * 2)
  pure (Rate i ou cr w5 w1)

data ModelPrice = ModelPrice
  { mpId       :: !Int
  , mpMatch    :: !Text
  , mpLabel    :: !Text
  , mpBase     :: !Rate
  , mpLong     :: !(Maybe (Int, Rate)) -- ^ (prompt-token threshold, rate above it)
  , mpFastMult :: !Double
  , mpNote     :: !(Maybe Text)
  }

instance FromJSON ModelPrice where
  parseJSON = withObject "ModelPrice" $ \o -> do
    let mpId = 0
    mpMatch    <- o .: "match"
    mpLabel    <- o .:? "label" .!= mpMatch
    mpBase     <- parseRate o
    mpLong     <- o .:? "long_context" >>= traverse (\l -> do
                    above <- l .: "above"
                    r <- parseRate l
                    pure (above, r))
    mpFastMult <- o .:? "fast_multiplier" .!= 1
    mpNote     <- o .:? "note"
    pure ModelPrice{..}

newtype Pricing = Pricing [ModelPrice] -- ^ sorted longest match first

pricingModels :: Pricing -> [ModelPrice]
pricingModels (Pricing ms) = sortOn mpMatch ms

loadPricing :: FilePath -> IO Pricing
loadPricing fp = eitherDecodeFileStrict fp >>= \case
  Left err -> fail ("pricing: " <> err)
  Right v  -> case parseEither (withObject "pricing" (.: "models")) v of
    Left err -> fail ("pricing: " <> err)
    Right ms ->
      let withId = [ m { mpId = i } | (i, m) <- zip [0..] ms ]
      in pure (Pricing (sortOn (Down . T.length . mpMatch) withId))

-- | The price entry for a model id: its longest matching prefix.
matchModel :: Pricing -> Text -> Maybe ModelPrice
matchModel (Pricing ms) model = case filter ((`T.isPrefixOf` model) . mpMatch) ms of
  (mp : _) -> Just mp
  []       -> Nothing

-- | (cost in USD, whether the model had a price).
priceEvent :: Pricing -> UsageEvent -> (Double, Bool)
priceEvent pr UsageEvent{..} =
  case matchModel pr ueModel of
    Nothing -> (0, False)
    Just mp ->
      let promptToks = ueInput + ueCacheRead + ueCacheWrite5m + ueCacheWrite1h
          Rate{..} = case mpLong mp of
            Just (above, r) | promptToks > above -> r
            _                                    -> mpBase mp
          mult = if ueSpeed == Just "fast" then mpFastMult mp else 1
          f n r = fromIntegral n * r
          usd = ( f ueInput rInput + f ueOutput rOutput + f ueCacheRead rCacheRead
                + f ueCacheWrite5m rCacheWrite5m + f ueCacheWrite1h rCacheWrite1h ) / 1e6
      in (usd * mult, True)
