module Main (main) where

import Control.Concurrent.Async (mapConcurrently_)
import Control.Monad.IO.Class (liftIO)
import Data.Aeson (Result(..), Value, fromJSON)
import qualified Data.ByteString.Lazy.Char8 as BLC
import qualified Data.Map.Strict as M
import Data.String (fromString)
import Data.Text (Text)
import qualified Data.Text as T
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Time.Zones (loadLocalTZ)
import Lucid (Html)
import Network.Wai.Application.Static (defaultWebAppSettings)
import Network.Wai.Handler.Warp
import Servant
import System.FilePath ((</>))
import WaiAppStatic.Types (MaxAge(..), StaticSettings(..))
import System.IO (BufferMode(..), hSetBuffering, stdout)

import Api
import Config
import Db
import Pages
import Pricing
import Registry
import Types

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  cfg <- loadConfig
  pr  <- loadPricing (cfgConfigDir cfg </> "pricing.json")
  reg <- loadRegistry (cfgConfigDir cfg </> "projects.json")
  tok <- loadTokens (cfgTokens cfg)
  db  <- openDb (cfgDb cfg)
  tz  <- loadLocalTZ
  n   <- reprice db pr reg
  putStrLn ("dev-hub: repriced " <> show n <> " events; " <> show (length (regProjects reg))
            <> " projects; listening on " <> show (cfgBind cfg) <> ":" <> show (cfgPort cfg))
  let env = Env cfg db pr reg tok tz
      app = serve api (server env)
      runOne h = runSettings (setHost (fromString h) . setPort (cfgPort cfg) $ defaultSettings) app
  mapConcurrently_ runOne (cfgBind cfg)

now :: IO Int
now = floor <$> getPOSIXTime

server :: Env -> Server API
server env =
       html (overviewPage env =<< now)
  :<|> (\hxReq hxHist t h w g p m mt -> html (now >>= \n -> usagePage env n (UsageQuery hxReq hxHist t h w g p m mt)))
  :<|> html (projectsPage env =<< now)
  :<|> html (hostsPage env =<< now)
  :<|> html (pricingPage env)
  :<|> ingestUsage
  :<|> ingestSnapshot
  :<|> registry
  :<|> pure "ok"
  :<|> staticFiles (cfgStatic (envCfg env))
  where
    html :: IO (Html ()) -> Handler (Html ())
    html = liftIO

    hostFor :: Maybe Text -> Handler Text
    hostFor hdr = case hdr >>= T.stripPrefix "Bearer " . T.strip of
      Just t | Just h <- M.lookup t (envTokens env) -> pure h
      _ -> throwError err401 { errBody = "missing or unknown collector token" }

    ingestUsage hdr batch = do
      h <- hostFor hdr
      if h /= ubHost batch then throwError err403 { errBody = "token is not for this host" } else do
        n <- liftIO (now >>= \t -> upsertUsage (envDb env) (envPricing env) (envReg env) t batch)
        pure (IngestResult n)

    ingestSnapshot hdr (body :: Value) = do
      h <- hostFor hdr
      case fromJSON body of
        Error e -> throwError err400 { errBody = BLC.pack ("bad snapshot: " <> e) }
        Success s
          | snHost s /= h -> throwError err403 { errBody = "token is not for this host" }
          | otherwise -> do
              liftIO (now >>= \t -> saveSnapshot (envDb env) h t body)
              pure (IngestResult 1)

    registry hdr = do
      _ <- hostFor hdr
      pure (regRaw (envReg env))

-- | /static with max-age=0 and content-hash ETags: browsers revalidate on every
--   load (a 304 when unchanged), so CSS/JS edits show up at once. No listings.
staticFiles :: FilePath -> Tagged Handler Application
staticFiles dir = serveDirectoryWith (defaultWebAppSettings dir) { ssMaxAge = MaxAgeSeconds 0 }
