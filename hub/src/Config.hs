module Config (Config(..), loadConfig, Tokens, loadTokens) where

import Data.Aeson (eitherDecodeFileStrict)
import Data.Char (isSpace)
import Data.List (dropWhileEnd)
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import System.Directory (doesFileExist)
import System.Environment (lookupEnv)
import System.FilePath ((</>))
import Text.Read (readMaybe)

data Config = Config
  { cfgDb        :: FilePath
  , cfgConfigDir :: FilePath -- ^ pricing.json, projects.json
  , cfgTokens    :: FilePath -- ^ {"<token>": "<host>"}; kept out of git
  , cfgStatic    :: FilePath
  , cfgBind      :: [String]
  , cfgPort      :: Int
  , cfgHosts     :: [Text]   -- ^ display order of machines
  , cfgAllowedHosts :: [Text] -- ^ Host names served besides IP literals and localhost (DNS-rebinding guard)
  }

loadConfig :: IO Config
loadConfig = do
  let env k d = fromMaybe d <$> lookupEnv k
  db     <- env "HUB_DB" "hub.db"
  cdir   <- env "HUB_CONFIG" "../config"
  toks   <- env "HUB_TOKENS" (cdir </> "tokens.json")
  static <- env "HUB_STATIC" "static"
  bind   <- env "HUB_BIND" "127.0.0.1"
  port   <- env "HUB_PORT" "8000"
  hosts  <- env "HUB_HOSTS" "workstation"
  allow  <- env "HUB_ALLOWED_HOSTS" ""
  portN  <- maybe (fail ("HUB_PORT is not a number: " <> port)) pure (readMaybe port)
  pure Config
    { cfgDb = db, cfgConfigDir = cdir, cfgTokens = toks, cfgStatic = static
    , cfgBind = splitComma bind
    , cfgPort = portN
    , cfgHosts = map T.pack (splitComma hosts)
    , cfgAllowedHosts = map (T.toLower . T.pack) (splitComma allow) }

-- | "a, b,,c " -> ["a","b","c"]
splitComma :: String -> [String]
splitComma s = case break (== ',') s of
  (a, [])     -> keep a
  (a, _ : bs) -> keep a ++ splitComma bs
  where
    keep x = let t = dropWhileEnd isSpace (dropWhile isSpace x) in [t | not (null t)]

type Tokens = M.Map Text Text

loadTokens :: FilePath -> IO Tokens
loadTokens fp = do
  exists <- doesFileExist fp
  if not exists
    then do
      putStrLn ("dev-hub: note: tokens file not found at " <> fp <> "; API ingestion will reject collector requests until configured")
      pure M.empty
    else eitherDecodeFileStrict fp >>= either (fail . ("tokens: " <>)) pure
