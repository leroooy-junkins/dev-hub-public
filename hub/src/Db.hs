-- | SQLite storage. One connection guarded by an MVar: the load is a handful of
--   collector posts every few minutes plus page views, so serialising is fine.
module Db
  ( Db, openDb, withConn
  , upsertUsage, reprice
  , saveSnapshot, loadSnapshots, lastIngest
  , Filter(..), emptyFilter, Agg(..), sumAggs, aggregate, seriesBy, distinctValues, unpricedModels
  , GroupBy(..), groupExpr
  ) where

import Control.Concurrent.MVar
import Control.Monad (unless, when)
import qualified Data.ByteString.Lazy as BL
import Data.Aeson (Value, encode)
import Data.Containers.ListUtils (nubOrd)
import Data.Maybe (catMaybes)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Data.Time.Clock.POSIX (utcTimeToPOSIXSeconds)
import Database.SQLite.Simple
import Database.SQLite.Simple.ToField (ToField(..))
import Pricing
import Registry
import Types

newtype Db = Db (MVar Connection)

openDb :: FilePath -> IO Db
openDb fp = do
  c <- open fp
  mapM_ (execute_ c)
    [ "PRAGMA journal_mode=WAL"
    , "PRAGMA busy_timeout=5000"
    , "PRAGMA synchronous=NORMAL"
    , "CREATE TABLE IF NOT EXISTS usage_events (\
      \ host TEXT NOT NULL, tool TEXT NOT NULL, id TEXT NOT NULL,\
      \ session TEXT NOT NULL, ts TEXT NOT NULL, ts_epoch INTEGER NOT NULL,\
      \ model TEXT NOT NULL, project TEXT, proj TEXT NOT NULL DEFAULT 'other', app TEXT, speed TEXT,\
      \ input INTEGER NOT NULL, output INTEGER NOT NULL, cache_read INTEGER NOT NULL,\
      \ cache_write_5m INTEGER NOT NULL, cache_write_1h INTEGER NOT NULL, thinking INTEGER NOT NULL,\
      \ cost_usd REAL NOT NULL, priced INTEGER NOT NULL,\
      \ PRIMARY KEY (host, tool, id))"
    , "CREATE INDEX IF NOT EXISTS ix_usage_ts ON usage_events(ts_epoch)"
    , "CREATE INDEX IF NOT EXISTS ix_usage_session ON usage_events(session)"
    , "CREATE INDEX IF NOT EXISTS ix_usage_proj_ts ON usage_events(proj, ts_epoch)"
    , "CREATE INDEX IF NOT EXISTS ix_usage_host_ts ON usage_events(host, ts_epoch)"
    , "CREATE INDEX IF NOT EXISTS ix_usage_model_ts ON usage_events(model, ts_epoch)"
    , "CREATE INDEX IF NOT EXISTS ix_usage_unpriced ON usage_events(model) WHERE priced = 0"
    , "CREATE TABLE IF NOT EXISTS snapshots (host TEXT PRIMARY KEY, received INTEGER NOT NULL, body TEXT NOT NULL)"
    , "CREATE TABLE IF NOT EXISTS ingest_log (host TEXT NOT NULL, kind TEXT NOT NULL,\
      \ received INTEGER NOT NULL, n INTEGER NOT NULL, PRIMARY KEY (host, kind))"
    ]
  Db <$> newMVar c

withConn :: Db -> (Connection -> IO a) -> IO a
withConn (Db mv) = withMVar mv

data Row = Row Text Text UsageEvent Text Double Bool

instance ToRow Row where
  toRow (Row host tool UsageEvent{..} proj cost priced) =
    [ toField host, toField tool, toField ueId, toField ueSession
    , toField (show ueTs), toField (epochOf ueTs), toField ueModel, toField ueProject
    , toField proj, toField ueApp, toField ueSpeed
    , toField ueInput, toField ueOutput, toField ueCacheRead
    , toField ueCacheWrite5m, toField ueCacheWrite1h, toField ueThinking
    , toField cost, toField priced ]
    where epochOf t = floor (utcTimeToPOSIXSeconds t) :: Int

-- | Idempotent: a re-sent event replaces the stored one (later transcript
--   lines for the same message carry the final token counts).
upsertUsage :: Db -> Pricing -> Registry -> Int -> UsageBatch -> IO Int
upsertUsage db pr reg now UsageBatch{..} = withConn db $ \c -> do
  let rows = [ Row ubHost ubTool e (attribute reg (ueProject e)) cost ok
             | e <- ubEvents, let (cost, ok) = priceEvent pr e ]
  withTransaction c $ do
    executeMany c
      "INSERT INTO usage_events (host,tool,id,session,ts,ts_epoch,model,project,proj,app,speed,\
      \ input,output,cache_read,cache_write_5m,cache_write_1h,thinking,cost_usd,priced)\
      \ VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)\
      \ ON CONFLICT(host,tool,id) DO UPDATE SET session=excluded.session, ts=excluded.ts,\
      \ ts_epoch=excluded.ts_epoch, model=excluded.model, project=excluded.project, proj=excluded.proj,\
      \ app=excluded.app, speed=excluded.speed, input=excluded.input, output=excluded.output,\
      \ cache_read=excluded.cache_read, cache_write_5m=excluded.cache_write_5m,\
      \ cache_write_1h=excluded.cache_write_1h, thinking=excluded.thinking,\
      \ cost_usd=excluded.cost_usd, priced=excluded.priced" rows
    logIngest c ubHost ("usage:" <> ubTool) now (length rows)
  pure (length rows)

logIngest :: Connection -> Text -> Text -> Int -> Int -> IO ()
logIngest c host kind now n = execute c
  "INSERT INTO ingest_log (host,kind,received,n) VALUES (?,?,?,?)\
  \ ON CONFLICT(host,kind) DO UPDATE SET received=excluded.received, n=excluded.n"
  (host, kind, now, n)

-- | Recompute cost and project attribution for every row, so edits to
--   pricing.json or projects.json apply retroactively on restart.
--   Only updates rows whose values actually differ to avoid unnecessary WAL churn.
reprice :: Db -> Pricing -> Registry -> IO Int
reprice db pr reg = withConn db $ \c -> do
  rows <- query_ c "SELECT host,tool,id,model,project,speed,input,output,cache_read,\
                   \cache_write_5m,cache_write_1h,cost_usd,priced,proj FROM usage_events"
  let upd = [ (cost, ok, newProj, host, tool, i)
            | (host, tool, i, model, project) :. (speed, inp, out, cr, w5, w1, oldCost, oldPriced, oldProj)
                <- (rows :: [(Text, Text, Text, Text, Maybe Text) :. (Maybe Text, Int, Int, Int, Int, Int, Double, Bool, Text)])
            , let ev = UsageEvent i "" epoch0 model project Nothing speed inp out cr w5 w1 0
            , let (cost, ok) = priceEvent pr ev
                  newProj = attribute reg project
            , cost /= oldCost || ok /= oldPriced || newProj /= oldProj ]
  unless (null upd) $ withTransaction c $ executeMany c
    "UPDATE usage_events SET cost_usd=?, priced=?, proj=? WHERE host=? AND tool=? AND id=?" upd
  pure (length upd)
  where epoch0 = read "1970-01-01 00:00:00 UTC"

saveSnapshot :: Db -> Text -> Int -> Value -> IO ()
saveSnapshot db host now body = withConn db $ \c -> do
  execute c "INSERT INTO snapshots (host,received,body) VALUES (?,?,?)\
            \ ON CONFLICT(host) DO UPDATE SET received=excluded.received, body=excluded.body"
    (host, now, TE.decodeUtf8 (BL.toStrict (encode body)))
  logIngest c host "snapshot" now 1

loadSnapshots :: Db -> IO [(Text, Int, Text)]
loadSnapshots db = withConn db $ \c -> query_ c "SELECT host, received, body FROM snapshots"

-- | (host, kind, received epoch, rows)
lastIngest :: Db -> IO [(Text, Text, Int, Int)]
lastIngest db = withConn db $ \c -> query_ c "SELECT host, kind, received, n FROM ingest_log"

-- * Aggregation

data Filter = Filter
  { fTool    :: Maybe Text
  , fHost    :: Maybe Text
  , fSince   :: Int        -- ^ epoch seconds, inclusive
  , fProject :: Maybe Text -- ^ project slug
  , fModel   :: Maybe Text
  }

emptyFilter :: Filter
emptyFilter = Filter Nothing Nothing 0 Nothing Nothing

whereOf :: Filter -> (Text, [SQLData])
whereOf Filter{..} =
  let cs = catMaybes
        [ Just ("ts_epoch >= ?", toField fSince)
        , (\v -> ("tool = ?", toField v)) <$> fTool
        , (\v -> ("host = ?", toField v)) <$> fHost
        , (\v -> ("proj = ?", toField v)) <$> fProject
        , (\v -> ("model = ?", toField v)) <$> fModel ]
  in (" WHERE " <> T.intercalate " AND " (map fst cs), map snd cs)

data GroupBy = GTotal | GHost | GTool | GModel | GProject | GCwd | GSession | GDay | GHour
  deriving stock (Eq, Show, Enum, Bounded)

groupExpr :: GroupBy -> Text
groupExpr = \case
  GTotal   -> "'total'"
  GHost    -> "host"
  GTool    -> "tool"
  GModel   -> "model"
  GProject -> "proj"
  GCwd     -> "COALESCE(project,'(none)')"
  GSession -> "session"
  GDay     -> "date(ts_epoch,'unixepoch','localtime')"
  GHour    -> "strftime('%Y-%m-%d %H:00',ts_epoch,'unixepoch','localtime')"

data Agg = Agg
  { aKey        :: Text
  , aSessions   :: Int
  , aCalls      :: Int
  , aInput      :: Int
  , aOutput     :: Int
  , aCacheRead  :: Int
  , aCacheWrite :: Int
  , aCost       :: Double
  , aFirst      :: Int
  , aLast       :: Int
  , aModels     :: Text -- ^ comma-joined distinct models
  , aProjects   :: Text -- ^ comma-joined distinct project slugs
  , aHosts      :: Text
  }

-- | Combine rows of one window into its total. Exact only when the rows split sessions
--   disjointly (e.g. by host: a session belongs to one host); empty input -> Nothing.
sumAggs :: [Agg] -> Maybe Agg
sumAggs [] = Nothing
sumAggs as = Just Agg
  { aKey = "", aSessions = s aSessions, aCalls = s aCalls, aInput = s aInput, aOutput = s aOutput
  , aCacheRead = s aCacheRead, aCacheWrite = s aCacheWrite, aCost = sum (map aCost as)
  , aFirst = minimum (map aFirst as), aLast = maximum (map aLast as)
  , aModels = u aModels, aProjects = u aProjects, aHosts = u aHosts }
  where
    s f = sum (map f as)
    u f = T.intercalate "," (nubOrd (filter (not . T.null) (concatMap (T.splitOn "," . f) as)))

instance FromRow Agg where
  fromRow = Agg <$> field <*> field <*> field <*> field <*> field <*> field <*> field
                <*> field <*> field <*> field <*> field <*> field <*> field

aggregate :: Db -> Filter -> GroupBy -> IO [Agg]
aggregate db f g = withConn db $ \c -> do
  let (w, ps) = whereOf f
      k = groupExpr g
      sql = "SELECT " <> k <> " AS k, COUNT(DISTINCT session), COUNT(*),\
            \ COALESCE(SUM(input),0), COALESCE(SUM(output),0), COALESCE(SUM(cache_read),0),\
            \ COALESCE(SUM(cache_write_5m + cache_write_1h),0), COALESCE(SUM(cost_usd),0),\
            \ COALESCE(MIN(ts_epoch),0), COALESCE(MAX(ts_epoch),0),\
            \ COALESCE(group_concat(DISTINCT model),''), COALESCE(group_concat(DISTINCT proj),''),\
            \ COALESCE(group_concat(DISTINCT host),'')\
            \ FROM usage_events" <> w <> " GROUP BY k"
  rows <- query c (Query sql) ps
  -- an empty filter with GTotal still yields one row of zeros; drop it
  pure [ r | r <- rows, aCalls r > 0 ]

-- | (bucket, series, cost, fresh tokens) for the stacked time chart.
seriesBy :: Db -> Filter -> GroupBy -> GroupBy -> IO [(Text, Text, Double, Int)]
seriesBy db f bucket series = withConn db $ \c -> do
  let (w, ps) = whereOf f
      sql = "SELECT " <> groupExpr bucket <> " AS b, " <> groupExpr series <> " AS s,\
            \ SUM(cost_usd), SUM(input + output + cache_write_5m + cache_write_1h)\
            \ FROM usage_events" <> w <> " GROUP BY b, s ORDER BY b"
  query c (Query sql) ps

distinctValues :: Db -> Text -> IO [Text]
distinctValues db col = withConn db $ \c -> do
  when (col `notElem` ["model", "proj", "host", "tool"]) (fail "bad column")
  map fromOnly <$> query_ c (Query ("SELECT DISTINCT " <> col <> " FROM usage_events ORDER BY 1"))

unpricedModels :: Db -> IO [(Text, Int)]
unpricedModels db = withConn db $ \c ->
  query_ c "SELECT model, COUNT(*) FROM usage_events WHERE priced = 0 GROUP BY model ORDER BY 2 DESC"
