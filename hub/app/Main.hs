module Main (main) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.Async (mapConcurrently_)
import Control.Exception (SomeException, try)
import Control.Monad (when)
import Control.Monad.IO.Class (liftIO)
import Data.Aeson (Result(..), Value, fromJSON, object, (.=))
import Data.Bits (xor, (.|.))
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BC
import Data.Char (isDigit, isHexDigit, isSpace)
import qualified Data.ByteString.Lazy.Char8 as BLC
import Data.IORef (atomicModifyIORef', newIORef)
import qualified Data.Map.Strict as M
import Data.Maybe (isJust)
import Data.String (fromString)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Time.Zones (loadLocalTZ)
import Data.Word (Word8)
import Lucid (Html)
import Network.HTTP.Types (hContentType, mkStatus, status401)
import Network.Wai (Middleware, RequestBodyLength(..), getRequestBodyChunk, mapResponseHeaders, pathInfo, rawPathInfo, requestBodyLength, requestHeaderHost, requestHeaders, responseLBS, setRequestBodyChunks)
import Network.Wai.Application.Static (defaultWebAppSettings)
import Network.Wai.Handler.Warp
import Servant
import System.FilePath ((</>))
import Text.Read (readMaybe)
import WaiAppStatic.Types (MaxAge(..), StaticSettings(..))
import System.Environment (getArgs)
import System.Exit (die, exitSuccess)
import System.IO (BufferMode(..), hPutStrLn, hSetBuffering, stderr, stdout)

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
  when (null (cfgBind cfg)) $ die "dev-hub: HUB_BIND is empty; nothing to listen on"
  pr  <- loadPricing (cfgConfigDir cfg </> "pricing.json")
  reg <- loadRegistry (cfgConfigDir cfg </> "projects.json")
  -- `dev-hub --check-config` validates pricing.json and projects.json, then exits
  args <- getArgs
  when ("--check-config" `elem` args) $ do
    putStrLn ("config ok: " <> show (length (regProjects reg)) <> " projects")
    exitSuccess
  tok <- loadTokens (cfgTokens cfg)
  db  <- openDb (cfgDb cfg)
  tz  <- loadLocalTZ
  n   <- reprice db pr reg
  putStrLn ("dev-hub: repriced " <> show n <> " events; " <> show (length (regProjects reg))
            <> " projects; listening on " <> show (cfgBind cfg) <> ":" <> show (cfgPort cfg))
  let env = Env cfg db pr reg tok tz
      app = securityHeaders (hostGuard (cfgAllowedHosts cfg) (bodyLimit tok (serve api (server env))))
      -- Each address binds independently: one that isn't up yet (e.g. a VPN IP
      -- at boot) is retried without taking the other listeners down.
      runOne h = do
        r <- try (runSettings (setHost (fromString h) . setPort (cfgPort cfg) $ defaultSettings) app)
        case r of
          Right () -> pure ()
          Left e -> do
            hPutStrLn stderr ("dev-hub: listener " <> h <> " failed: " <> show (e :: SomeException) <> "; retrying in 5s")
            threadDelay 5000000
            runOne h
  mapConcurrently_ runOne (cfgBind cfg)

now :: IO Int
now = floor <$> getPOSIXTime

constantTimeEq :: BS.ByteString -> BS.ByteString -> Bool
constantTimeEq a b =
  let !lenA = BS.length a
      !lenB = BS.length b
      go !i !acc
        | i >= lenA = acc
        | otherwise =
            let !ba = BS.index a i
                !bb = if i < lenB then BS.index b i else 0
            in go (i + 1) (acc .|. (ba `xor` bb))
      !diff = go 0 (0 :: Word8)
  in diff == 0 && lenA == lenB

securityHeaders :: Middleware
securityHeaders app req respond = app req (\r -> respond (mapResponseHeaders addHdrs r))
  where
    addIfMissing k v hs = if isJust (lookup k hs) then hs else (k, v) : hs
    addHdrs = addIfMissing "X-Content-Type-Options" "nosniff"
            . addIfMissing "Referrer-Policy" "same-origin"
            . addIfMissing "X-Frame-Options" "DENY"

bodyLimit :: Tokens -> Middleware
bodyLimit toks app req respond
  | isApi && not validBearer =
      respond $ responseLBS status401 [(hContentType, "text/plain; charset=utf-8")] "missing or unknown collector token\n"
  | otherwise = case requestBodyLength req of
      KnownLength n | n > fromIntegral lim -> tooLarge
                    | n == 0 -> app req respond
      _ -> readUpTo 0 [] >>= \case
        Nothing -> tooLarge
        Just chunks -> do
          rest <- newIORef chunks
          let next = atomicModifyIORef' rest (\case [] -> ([], BS.empty); c : cs -> (cs, c))
          app (setRequestBodyChunks next req) respond
  where
    p = pathInfo req
    isApi = take 2 p == ["api", "v1"]
    validBearer = case lookup "Authorization" (requestHeaders req) >>= BS.stripPrefix "Bearer " . BC.dropWhile isSpace of
      Just tokB ->
        let trimmed = fst (BC.spanEnd isSpace tokB)
        in foldl' (\acc (k, _) -> let !eq = constantTimeEq (TE.encodeUtf8 k) trimmed in acc || eq) False (M.toList toks)
      Nothing -> False
    lim :: Int
    lim = if isApi then 16 * 1024 * 1024 else 64 * 1024
    readUpTo total acc = do
      c <- getRequestBodyChunk req
      if BS.null c then pure (Just (reverse acc))
      else let t = total + BS.length c in if t > lim then pure Nothing else readUpTo t (c : acc)
    tooLarge = respond $ responseLBS (mkStatus 413 "Payload Too Large")
      [(hContentType, "text/plain; charset=utf-8")] "Request body too large.\n"

-- | DNS-rebinding guard. A page that rebinds its own name to this address still sends
--   its own name as Host, so only IP literals, localhost and HUB_ALLOWED_HOSTS are
--   served (421 otherwise). /healthz is exempt so health checks need no Host.
hostGuard :: [Text] -> Middleware
hostGuard allowed app req respond
  | rawPathInfo req == "/healthz" || maybe False ok (requestHeaderHost req) = app req respond
  | otherwise = respond $ responseLBS (mkStatus 421 "Misdirected Request")
      [(hContentType, "text/plain; charset=utf-8")] "Unknown Host. Add it to HUB_ALLOWED_HOSTS.\n"
  where
    ok raw = let n = hostName (T.toLower (TE.decodeLatin1 raw))
             in isIPv6Bracketed n || isIPv4 n || n == "localhost" || n `elem` allowed
    -- "[::1]:8000" -> "[::1]"; "hub.example.:80" -> "hub.example"
    hostName h
      | "[" `T.isPrefixOf` h = T.takeWhile (/= ']') h <> "]"
      | otherwise = T.dropWhileEnd (== '.') (T.takeWhile (/= ':') h)
    isIPv6Bracketed n =
      "[" `T.isPrefixOf` n && "]" `T.isSuffixOf` n &&
      let inner = T.drop 1 (T.dropEnd 1 n)
      in not (T.null inner) && ":" `T.isInfixOf` inner &&
         T.all (\c -> isHexDigit c || c == ':' || c == '.' || c == '%') inner
    isIPv4 n = case T.splitOn "." n of
      ps@[_, _, _, _] -> all validOctet ps
      _ -> False
      where
        validOctet p = not (T.null p) && T.length p <= 3 && T.all isDigit p &&
                       case readMaybe (T.unpack p) of
                         Just (v :: Int) -> v >= 0 && v <= 255
                         Nothing -> False

server :: Env -> Server API
server env =
       html (overviewPage env =<< now)
  :<|> (\t h w g p m mt -> html (now >>= \n -> usagePage env n (UsageQuery t h w g p m mt)))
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
      Just t ->
        let tokBytes = TE.encodeUtf8 t
            step acc (k, h) =
              let !eq = constantTimeEq (TE.encodeUtf8 k) tokBytes
              in case acc of
                   Just _  -> acc
                   Nothing -> if eq then Just h else Nothing
        in case foldl' step Nothing (M.toList (envTokens env)) of
          Just h  -> pure h
          Nothing -> throwError err401 { errBody = "missing or unknown collector token" }
      Nothing -> throwError err401 { errBody = "missing or unknown collector token" }

    ingestUsage hdr batch = do
      h <- hostFor hdr
      if h /= ubHost batch then throwError err403 { errBody = "token is not for this host" } else do
        when (ubSkipped batch > 0) $ liftIO $ putStrLn
          ("ingest " <> T.unpack h <> "/" <> T.unpack (ubTool batch) <> ": skipped " <> show (ubSkipped batch) <> " malformed events")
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
      -- collectors only need each project's slug and paths, not the display text
      let reg = envReg env
      pure $ object
        [ "home" .= regHome reg
        , "projects" .= [ object ["slug" .= pSlug p, "paths" .= pPaths p] | p <- regProjects reg ] ]

-- | /static with max-age=0 and content-hash ETags: browsers revalidate on every
--   load (a 304 when unchanged), so CSS/JS edits show up at once. No listings.
staticFiles :: FilePath -> Tagged Handler Application
staticFiles dir = serveDirectoryWith (defaultWebAppSettings dir) { ssMaxAge = MaxAgeSeconds 0 }
