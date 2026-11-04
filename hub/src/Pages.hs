-- | Server-rendered pages (Lucid + htmx). Everything here is read-only.
module Pages
  ( Env(..), localDayOf, localDayUTC, overviewPage, usagePage, projectsPage, hostsPage, pricingPage
  , UsageQuery(..)
  ) where

import Control.Monad (forM, forM_, unless, when)
import Data.Aeson (eitherDecodeStrict)
import Data.Containers.ListUtils (nubOrd)
import Data.List (find, nubBy, sortOn)
import qualified Data.Map.Strict as M
import Data.Maybe (fromMaybe, isJust, listToMaybe)
import Data.Ord (Down(..))
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Text.Encoding as TE
import Data.Time
import Data.Time.Clock.POSIX (posixSecondsToUTCTime, utcTimeToPOSIXSeconds)
import Data.Time.Zones (TZ, localTimeToUTCTZ, utcToLocalTimeTZ)
import Lucid
import Lucid.Base (makeAttributes)
import Network.HTTP.Types.URI (urlEncode)
import Text.Printf (printf)

import Config
import Db
import Pricing
import Registry
import Types

data Env = Env
  { envCfg     :: Config
  , envDb      :: Db
  , envPricing :: Pricing
  , envReg     :: Registry
  , envTokens  :: Tokens
  , envTz      :: TZ -- ^ full zone rules, so past timestamps get their own DST offset
  }

localDayUTC :: TZ -> UTCTime -> Day
localDayUTC tz = localDay . utcToLocalTimeTZ tz

localDayOf :: TZ -> Int -> Day
localDayOf tz = localDayUTC tz . posixSecondsToUTCTime . fromIntegral

-- * Layout

page :: Text -> Text -> Html () -> Html ()
page active title body = doctypehtml_ $ do
  head_ $ do
    meta_ [charset_ "utf-8"]
    meta_ [name_ "viewport", content_ "width=device-width, initial-scale=1"]
    title_ (toHtml (title <> " · Dev Hub"))
    link_ [rel_ "stylesheet", href_ "/static/app.css"]
    link_ [rel_ "icon", href_ "/static/favicon.svg"]
    script_ [src_ "/static/htmx.min.js", defer_ ""] ("" :: Text)
    script_ [src_ "/static/app.js", defer_ ""] ("" :: Text)
  body_ $ do
    header_ [class_ "top"] $ div_ [class_ "wrap top-in"] $ do
      a_ [class_ "brand", href_ "/"] "Dev Hub"
      nav_ $ forM_ navItems $ \(href, label) ->
        a_ ([href_ href] <> [class_ "on" | label == active]) (toHtml label)
    main_ [class_ "wrap"] body
    div_ [id_ "tip", class_ "tip", makeAttributes "role" "tooltip", hidden_ ""] ""
  where
    navItems = [("/", "Overview"), ("/usage", "Usage"), ("/projects", "Projects"), ("/hosts", "Hosts"), ("/pricing", "Pricing")] :: [(Text, Text)]

attr :: Text -> Text -> Attributes
attr = makeAttributes

-- * Formatting

-- | Percent-encode a query-string value.
qv :: Text -> Text
qv = TE.decodeUtf8 . urlEncode True . TE.encodeUtf8

tshow :: Show a => a -> Text
tshow = T.pack . show

commas :: Integer -> Text
commas n
  | n < 0 = "-" <> commas (negate n)
  | otherwise = T.reverse . T.intercalate "," . T.chunksOf 3 . T.reverse $ tshow n

fmtUsd :: Double -> Text
fmtUsd x
  | x == 0 = "$0"
  | x < 0.01 = "<$0.01"
  | x < 1000 = T.pack (printf "$%.2f" x)
  | otherwise = "$" <> commas (round x)

fmtTok :: Int -> Text
fmtTok n
  | n < 1000 = tshow n
  | n < 1000000 = T.pack (printf "%.1fK" (d / 1e3))
  | n < 1000000000 = T.pack (printf "%.1fM" (d / 1e6))
  | otherwise = T.pack (printf "%.2fB" (d / 1e9))
  where d = fromIntegral n :: Double

fmtBytes :: Integer -> Text
fmtBytes b
  | b < 1024 ^ (3 :: Int) = T.pack (printf "%.0f MB" (d / 1024 ^ (2 :: Int)))
  | b < 1024 ^ (4 :: Int) = T.pack (printf "%.1f GB" (d / 1024 ^ (3 :: Int)))
  | otherwise = T.pack (printf "%.1f TB" (d / 1024 ^ (4 :: Int)))
  where d = fromIntegral b :: Double

pct :: Integer -> Integer -> Int
pct _ 0 = 0
pct a b = round (100 * fromIntegral a / fromIntegral b :: Double)

ago :: Int -> Int -> Text
ago now t
  | t <= 0 = "never"
  | s < 90 = "just now"
  | s < 3600 = tshow (s `div` 60) <> "m ago"
  | s < 172800 = tshow (s `div` 3600) <> "h ago"
  | otherwise = tshow (s `div` 86400) <> "d ago"
  where s = now - t

toolName :: Text -> Text
toolName = \case
  "claude" -> "Claude Code"
  "agy"    -> "Antigravity"
  t        -> t

projName :: Registry -> Text -> Text
projName reg s
  | s == homeSlug = "Home directory"
  | s == otherSlug = "Unassigned"
  | otherwise = maybe s pName (projectBySlug reg s)

-- * Windows

windows :: [(Text, Text, Int)] -- (key, label, seconds; 0 = lifetime)
windows = [("24h", "Last 24 hours", 86400), ("7d", "Last 7 days", 7 * 86400), ("30d", "Last 30 days", 30 * 86400), ("90d", "Last 90 days", 90 * 86400), ("all", "Lifetime", 0)]

windowSince :: Int -> Text -> Int
windowSince now k = case find (\(k', _, _) -> k' == k) windows of
  Just (_, _, 0) -> 0
  Just (_, _, s) -> now - s
  Nothing        -> now - 7 * 86400

-- * Snapshots

data HostView = HostView
  { hvName     :: Text
  , hvReceived :: Int
  , hvSnap     :: Maybe Snapshot
  }

hostViews :: Env -> IO [HostView]
hostViews env = do
  raw <- loadSnapshots (envDb env)
  let decoded = M.fromList [ (h, (r, either (const Nothing) Just (eitherDecodeStrict (TE.encodeUtf8 b)))) | (h, r, b) <- raw ]
      names = cfgHosts (envCfg env) <> [ h | (h, _, _) <- raw, h `notElem` cfgHosts (envCfg env) ]
  pure [ HostView n (maybe 0 fst (M.lookup n decoded)) (M.lookup n decoded >>= snd) | n <- names ]

staleAfter :: Int
staleAfter = 15 * 60

-- * Overview

overviewPage :: Env -> Int -> IO (Html ())
overviewPage env now = do
  let tz = envTz env
  hosts <- hostViews env
  usage <- usageCompact env now
  projAgg <- aggregate (envDb env) emptyFilter GProject
  unpriced <- unpricedModels (envDb env)
  let alerts = hostAlerts now hosts <> [ "No API price for model " <> m <> " (" <> commas (fromIntegral n) <> " calls) — add it to pricing.json" | (m, n) <- unpriced ]
      today = localDayOf tz now
  pure $ page "Overview" "Overview" $ do
    unless (null alerts) $ section_ [class_ "alerts"] $ ul_ $ forM_ alerts $ \a -> li_ (toHtml a)
    unless (null (regQuickLinks (envReg env))) $ section_ [class_ "quick-sec"] $ nav_ [class_ "quick", attr "aria-label" "Quick links"] $
      forM_ (regQuickLinks (envReg env)) $ \(QuickLink label url probe) -> do
        let (cls, tip) = linkStatus now hosts probe
        a_ ([href_ url, target_ "_blank", rel_ "noopener"] <> [attr "data-tip" tip | not (T.null tip)]) $ do
          unless (T.null cls) $ span_ [class_ ("dot " <> cls)] ""
          toHtml label
    section_ $ do
      h2_ "Machines"
      div_ [class_ "cards"] $ forM_ hosts (hostCard now)
    section_ $ do
      div_ [class_ "h2row"] $ do
        h2_ "AI usage"
        span_ [class_ "muted small", attr "title" "What the same tokens would cost at API list prices: a measure of usage, not necessarily what you are billed."] "API-equivalent $ · sessions"
        a_ [href_ "/usage", class_ "more right"] "Breakdowns →"
      usage
    section_ $ do
      div_ [class_ "h2row"] $ do
        h2_ "Projects"
        a_ [href_ "/projects", class_ "more right"] "Details →"
      projectSummary today tz hosts projAgg (envReg env)

-- | Dot class and tooltip from the container's last reported state.
linkStatus :: Int -> [HostView] -> Maybe (Text, Text) -> (Text, Text)
linkStatus _ _ Nothing = ("", "")
linkStatus now hosts (Just (h, c)) = case find ((== h) . hvName) hosts of
  Just HostView{hvSnap = Just s, hvReceived = r} | now - r <= staleAfter ->
    case find ((== c) . ctName) (snContainers s) of
      Just ct
        | ctState ct /= "running" -> ("bad", c <> " on " <> h <> ": " <> ctStatus ct)
        | "unhealthy" `T.isInfixOf` ctStatus ct -> ("warn", c <> " on " <> h <> ": " <> ctStatus ct)
        | otherwise -> ("ok", c <> " on " <> h <> ": " <> ctStatus ct)
      Nothing -> ("off", c <> " not reported by " <> h)
  _ -> ("off", h <> ": no recent collector report")

hostAlerts :: Int -> [HostView] -> [Text]
hostAlerts now hs = concatMap one hs
  where
    one HostView{..} = case hvSnap of
      Nothing -> [hvName <> ": no collector report yet"]
      Just s ->
        [ hvName <> ": last report " <> ago now hvReceived | now - hvReceived > staleAfter ]
        <> [ hvName <> ": " <> dMount d <> " is " <> tshow (pct (dUsed d) (dTotal d)) <> "% full"
           | Just si <- [snSystem s], d <- siDisks si, pct (dUsed d) (dTotal d) >= 90 ]
        <> [ hvName <> ": service " <> svName v <> " is down" <> detail (svDetail v) | v <- snServices s, not (svOk v) ]
        <> [ hvName <> ": container " <> ctName c <> " " <> ctStatus c
           | c <- snContainers s, ctState c /= "running" || "unhealthy" `T.isInfixOf` ctStatus c ]
        <> [ hvName <> ": collector: " <> e | e <- snErrors s ]
    detail t = if T.null t then "" else " (" <> t <> ")"

hostCard :: Int -> HostView -> Html ()
hostCard now HostView{..} = a_ [class_ "card host", href_ ("/hosts#" <> hvName)] $ do
  let fresh = now - hvReceived <= staleAfter
  div_ [class_ "card-h"] $ do
    span_ [class_ (if fresh then "dot ok" else "dot off")] ""
    strong_ (toHtml hvName)
    span_ [class_ "muted right"] (toHtml (if fresh then "online" else "seen " <> ago now hvReceived))
  case hvSnap of
    Nothing -> p_ [class_ "muted"] "Waiting for the first collector report."
    Just s -> do
      forM_ (snSystem s) $ \si -> dl_ [class_ "kv"] $ do
        dt_ "Load"; dd_ (toHtml (T.pack (printf "%.2f / %d cores" (siLoad1 si) (siCpus si))))
        dt_ "Memory"; meterDd (pct (siMemTotal si - siMemAvail si) (siMemTotal si)) (fmtBytes (siMemTotal si))
        forM_ (siDisks si) $ \d -> do
          dt_ [class_ "mono small"] (toHtml (dMount d)); meterDd (pct (dUsed d) (dTotal d)) (fmtBytes (dTotal d))
        forM_ (siTempC si) $ \t -> do dt_ "CPU temp"; dd_ (toHtml (T.pack (printf "%.0f °C" t)))
      forM_ (snOllama s) $ \o -> div_ [class_ "models"] $ do
        span_ [class_ "muted"] "Ollama: "
        if not (olOk o) then span_ "not reachable"
        else if null (olLoaded o) then span_ "idle"
        else toHtml (T.intercalate ", " (map omName (olLoaded o)))

-- | A dd with a thin fill bar, the percentage and the total.
meterDd :: Int -> Text -> Html ()
meterDd p total = dd_ [class_ "meter-dd", attr "data-tip" (tshow p <> "% of " <> total)] $ do
  span_ [class_ ("meter " <> lvl)] (span_ [attr "style" ("width:" <> tshow (max 0 (min 100 p)) <> "%")] "")
  span_ [class_ "small nowrap"] $ do
    toHtml (tshow p <> "%")
    span_ [class_ "muted"] (toHtml (" · " <> total))
  where lvl = if p >= 90 then "bad" else if p >= 75 then "warn" else "ok" :: Text

-- | One small table: assistants down, time windows across. Per-machine split and
--   token counts live in the hover tip; the full matrix is on /usage.
usageCompact :: Env -> Int -> IO (Html ())
usageCompact env now = do
  let tz = envTz env
  let ws = [ (k, short k) | (k, _, _) <- windows, k /= "90d" ]
      today = localDayOf tz now
      days = [ addDays (-13) today .. today ]
      since = floor (utcTimeToPOSIXSeconds (localTimeToUTCTZ tz (LocalTime (addDays (-13) today) midnight)))
  rows <- forM ["claude", "agy"] $ \tool -> do
    cells <- forM ws $ \(k, _) -> do
      let f = emptyFilter { fTool = Just tool, fSince = windowSince now k }
      byHost <- aggregate (envDb env) f GHost
      tot <- aggregate (envDb env) f GTotal
      pure (k, listToMaybe tot, byHost)
    daily <- aggregate (envDb env) emptyFilter { fTool = Just tool, fSince = since } GDay
    let perDay = [ (d, maybe 0 aCost (find ((== T.pack (showGregorian d)) . aKey) daily)) | d <- days ]
    pure (tool, cells, perDay)
  pure $ div_ [class_ "scroll"] $ table_ [class_ "grid mini"] $ do
    thead_ $ tr_ $ do
      th_ ""
      forM_ ws $ \(_, l) -> th_ [class_ "num"] (toHtml l)
      th_ [class_ "trend-h"] "Last 14 days"
    tbody_ $ forM_ rows $ \(tool, cells, perDay) -> tr_ $ do
      th_ [attr "scope" "row"] (toHtml (toolName tool))
      forM_ cells $ \(k, mt, byHost) -> td_ [class_ "num"] $ case mt of
        Just a | aSessions a > 0 -> a_ [href_ (usageHref tool k), attr "data-tip" (tip a byHost)] $ do
          span_ [class_ "strong"] (toHtml (fmtUsd (aCost a)))
          span_ [class_ "muted"] (toHtml (" · " <> tshow (aSessions a)))
        _ -> span_ [class_ "muted"] "—"
      td_ [class_ "trend"] (sparkBars today perDay)
  where
    short = \case "24h" -> "24 hours"; "7d" -> "7 days"; "30d" -> "30 days"; "all" -> "Lifetime"; k -> k
    tip a byHost = T.intercalate "\n" $
      [ tshow (aSessions a) <> (if aSessions a == 1 then " session · " else " sessions · ")
          <> fmtTok (aInput a + aOutput a + aCacheWrite a) <> " new · " <> fmtTok (aCacheRead a) <> " cached tokens" ]
      <> [ aKey h <> ": " <> fmtUsd (aCost h) <> " · " <> tshow (aSessions h) | length byHost > 1, h <- byHost ]
    usageHref t k = "/usage?tool=" <> t <> "&window=" <> k <> "&group=" <> (if k == "24h" then "model" else "day")

-- | Tiny daily bar chart; each bar carries its own hover tip.
sparkBars :: Day -> [(Day, Double)] -> Html ()
sparkBars today pts =
  term "svg" [ attr "viewBox" ("0 0 " <> tshow w <> " " <> tshow h), attr "width" (tshow w), attr "height" (tshow h)
             , class_ "spark", attr "role" "img", attr "aria-label" "Daily API-equivalent cost, last 14 days" ] $
    forM_ (zip [0 :: Int ..] pts) $ \(i, (d, v)) -> do
      let bh = if vmax <= 0 || v <= 0 then 1 else max 2 (v / vmax * fromIntegral (h - 1))
          x = i * (bw + gap)
          num :: Double -> Text
          num = T.pack . printf "%.1f"
      term "rect" [ attr "x" (tshow x), attr "y" (num (fromIntegral h - bh)), attr "width" (tshow bw), attr "height" (num bh)
                  , attr "rx" "1", class_ (if v <= 0 then "zero" else if d == today then "today" else "")
                  , attr "data-tip" (fmtDay today d <> ": " <> fmtUsd v) ] ("" :: Html ())
  where
    vmax = maximum (0 : map snd pts)
    bw = 6 :: Int; gap = 2; h = 22 :: Int
    w = length pts * (bw + gap) - gap

-- * Project timelines

-- | Dates and recent history for a project, merged from projects.json, every
--   machine's git report and the AI session log.
data Timeline = Timeline
  { tlStarted :: Maybe Day
  , tlUpdated :: Maybe UTCTime
  , tlUpdatedExact :: Bool  -- ^ False when tlUpdated is a date-only curated update (noon placeholder)
  , tlLatest  :: Maybe Text              -- ^ newest curated update, else newest commit
  , tlUpdates :: [Update]                -- ^ curated, newest first
  , tlCommits :: [(UTCTime, Text, Text)] -- ^ (time, repo label, subject), newest first
  }

timeline :: TZ -> [(Text, RepoStatus)] -> Maybe Agg -> Project -> Timeline
timeline tz rs ag p = Timeline{..}
  where
    posix = posixSecondsToUTCTime . fromIntegral
    tlUpdates = sortOn (Down . upDate) (pUpdates p)
    tlStarted = minMay $ maybe [] pure (pStarted p)
      <> [ localDayUTC tz t | (_, r) <- rs, Just t <- [rsFirstCommit r] ]
      <> [ localDayOf tz (aFirst a) | Just a <- [ag], aFirst a > 0 ]
    updSignals = [ (t, True) | (_, r) <- rs, Just t <- [rsLastCommit r] ]
      <> [ (posix (aLast a), True) | Just a <- [ag], aLast a > 0 ]
      <> [ (localTimeToUTCTZ tz (LocalTime (upDate u) midday), False) | u <- take 1 tlUpdates ]
    newest = maxMay updSignals
    tlUpdated = fst <$> newest
    tlUpdatedExact = maybe False snd newest
    repoNames = nubOrd [ T.takeWhileEnd (/= '/') (rsPath r) | (_, r) <- rs ]
    label r = if length repoNames > 1 then T.takeWhileEnd (/= '/') (rsPath r) else ""
    tlCommits = nubBy (\(t1, _, m1) (t2, _, m2) -> t1 == t2 && m1 == m2) $ sortOn (\(t, _, _) -> Down t)
      [ (cmTs c, label r, cmMsg c) | (_, r) <- rs, c <- rsRecent r ]
    tlLatest = case tlUpdates of
      (u : _) -> Just (upText u)
      [] -> case tlCommits of ((_, _, m) : _) -> Just m; [] -> Nothing
    minMay xs = if null xs then Nothing else Just (minimum xs)
    maxMay xs = if null xs then Nothing else Just (maximum xs)

-- | "Today", "Yesterday", "Oct 18", or "Oct 18, 2025" outside the current year.
fmtDay :: Day -> Day -> Text
fmtDay today d
  | d == today = "Today"
  | d == addDays (-1) today = "Yesterday"
  | otherwise = T.pack (formatTime defaultTimeLocale fmt d)
  where
    yr x = let (y, _, _) = toGregorian x in y
    fmt = if yr d == yr today then "%b %-d" else "%b %-d, %Y"

-- | A project's accent: "color" in projects.json, else its position.
projColor :: Registry -> Text -> Text
projColor reg slug = case lookup slug (zip (map pSlug (regProjects reg)) (zip [0 :: Int ..] (regProjects reg))) of
  Just (_, Project{pColor = Just c}) | c >= 1 && c <= 8 -> series c
  Just (_, Project{pColor = Just _}) -> neutral
  Just (i, _) -> series (i `mod` 8 + 1)
  Nothing -> neutral
  where
    series c = "var(--series-" <> tshow c <> ")"
    neutral = "var(--line-strong)"

projectTimelines :: TZ -> [HostView] -> [Agg] -> Registry -> [(Project, Timeline, [(Text, RepoStatus)])]
projectTimelines tz hosts allTime reg = sortOn (\(_, tl, _) -> Down (tlUpdated tl))
  [ (p, timeline tz rs (find ((== pSlug p) . aKey) allTime) p, rs)
  | p <- regProjects reg, let rs = reposFor hosts (pSlug p) ]

projectSummary :: Day -> TZ -> [HostView] -> [Agg] -> Registry -> Html ()
projectSummary today tz hosts allTime reg = div_ [class_ "scroll"] $ table_ [class_ "grid projects"] $ do
  thead_ $ tr_ $ do
    th_ "Project"; th_ "Started"; th_ "Updated"; th_ "Latest"; th_ "Git"
  tbody_ $ forM_ (projectTimelines tz hosts allTime reg) $ \(p, tl, rs) -> tr_ $ do
    td_ [class_ "pname", attr "style" ("--pc:" <> projColor reg (pSlug p))] $ do
      a_ [href_ ("/projects#" <> pSlug p)] (toHtml (pName p))
      unless (T.null (pDescription p)) $ div_ [class_ "small muted"] (toHtml (pDescription p))
    td_ [class_ "nowrap"] (dayCell (tlStarted tl))
    td_ [class_ "nowrap"] (dayCell (localDayUTC tz <$> tlUpdated tl))
    td_ [class_ "latest"] (maybe (span_ [class_ "muted"] "—") toHtml (tlLatest tl))
    td_ [class_ "nowrap"] (gitBrief rs)
  where
    dayCell = maybe (span_ [class_ "muted"] "—") (toHtml . fmtDay today)

-- | One short line of git state across all of a project's repos.
gitBrief :: [(Text, RepoStatus)] -> Html ()
gitBrief [] = span_ [class_ "muted"] "—"
gitBrief rs = span_ [attr "data-tip" detail] $
  if dirty == 0 && unpushed == 0
    then do span_ [class_ "dot ok"] ""; span_ [class_ "muted"] (if anyRemote then "clean" else "clean · local only")
    else do
      span_ [class_ "dot warn"] ""
      span_ [class_ "warn-t"] (toHtml (T.intercalate " · " (gitWarnings dirty unpushed)))
  where
    dirty = sum [ rsDirty r | (_, r) <- rs ]
    unpushed = sum [ n | (_, r) <- rs, Just n <- [rsAhead r] ]
    anyRemote = any (isJust . rsRemote . snd) rs
    detail = T.intercalate "\n" [ h <> " " <> rsPath r <> " (" <> rsBranch r <> ")" | (h, r) <- rs ]

reposFor :: [HostView] -> Text -> [(Text, RepoStatus)]
reposFor hosts slug = [ (hvName h, r) | h <- hosts, Just s <- [hvSnap h], r <- snRepos s, rsSlug r == slug ]

gitWarnings :: Int -> Int -> [Text]
gitWarnings dirty unpushed = [ tshow dirty <> " changed" | dirty > 0 ] <> [ tshow unpushed <> " unpushed" | unpushed > 0 ]

-- | "3 sessions", "1 branch": count, word, and the suffix used when n /= 1.
plural :: Int -> Text -> Text -> Text
plural n w suf = tshow n <> " " <> w <> (if n == 1 then "" else suf)

-- | "workstation/ledger main · 3 changed", one per repo, without chip boxes.
gitItem :: Bool -> Text -> RepoStatus -> Html ()
gitItem many h r = span_ [class_ "item", attr "data-tip" (h <> " " <> rsPath r)] $ do
  toHtml (if many then h <> "/" <> T.takeWhileEnd (/= '/') (rsPath r) else h)
  span_ [class_ "muted"] (toHtml (" " <> rsBranch r))
  let warns = gitWarnings (rsDirty r) (fromMaybe 0 (rsAhead r))
  unless (null warns) $ span_ [class_ "warn-t"] (toHtml (" · " <> T.intercalate " · " warns))
  when (rsAhead r == Nothing && isJust (rsRemote r)) $ span_ [class_ "muted"] " · no upstream"
  when (rsRemote r == Nothing) $ span_ [class_ "muted"] " · local only"
  unless (null (rsUnmerged r)) $ span_ [class_ "muted", attr "data-tip" (T.intercalate "\n" (rsUnmerged r))]
    (toHtml (" · " <> plural (length (rsUnmerged r)) "open branch" "es"))

-- * Usage explorer

data UsageQuery = UsageQuery
  { uqHxRequest, uqHxHistoryRestore :: Maybe Text
  , uqTool, uqHost, uqWindow, uqGroup, uqProject, uqModel, uqMetric :: Maybe Text
  }

groups :: [(Text, Text, GroupBy)]
groups = [("day", "Day", GDay), ("model", "Model", GModel), ("project", "Project", GProject), ("host", "Machine", GHost), ("tool", "Assistant", GTool), ("session", "Session", GSession), ("cwd", "Working directory", GCwd)]

usagePage :: Env -> Int -> UsageQuery -> IO (Html ())
usagePage env now UsageQuery{..} = do
  let nonEmpty = mfilter' (not . T.null)
      tool = nonEmpty uqTool
      host = nonEmpty uqHost
      pick ks d v = fromMaybe d (mfilter' (`elem` ks) v)
      win = pick [ k | (k, _, _) <- windows ] "7d" uqWindow
      grpKey = pick [ k | (k, _, _) <- groups ] "day" uqGroup
      grp = maybe GDay (\(_, _, g) -> g) (find (\(k, _, _) -> k == grpKey) groups)
      proj = nonEmpty uqProject
      model = nonEmpty uqModel
      metric = pick ["cost", "tokens"] "cost" uqMetric
      f = Filter tool host (windowSince now win) proj model
      bucket = if win == "24h" then GHour else GDay
  models <- distinctValues (envDb env) "model"
  projs <- distinctValues (envDb env) "proj"
  tot <- aggregate (envDb env) f GTotal
  rows <- aggregate (envDb env) f grp
  series <- seriesBy (envDb env) f bucket GHost
  let tz = envTz env
  firstTs <- case tot of
    (t : _) -> pure (aFirst t)
    [] -> pure now
  let buckets = bucketRange tz bucket (if win == "all" then firstTs else windowSince now win) now
      results = div_ [id_ "results"] $ do
        statTiles (case tot of (t : _) -> Just t; [] -> Nothing)
        chartCard (cfgHosts (envCfg env)) metric buckets series
        breakdownTable env now grp metric rows
      sel :: Text -> Text -> [(Text, Text)] -> Html ()
      sel nm cur opts = label_ [class_ "field"] $ do
        span_ (toHtml (fieldLabel nm))
        select_ [name_ nm] $ forM_ opts $ \(v, l) ->
          option_ ([value_ v] <> [selected_ "selected" | v == cur]) (toHtml l)
      form = form_ [ class_ "filters", action_ "/usage", method_ "get"
                   , attr "hx-get" "/usage", attr "hx-target" "#results", attr "hx-select" "#results"
                   , attr "hx-swap" "outerHTML", attr "hx-trigger" "change", attr "hx-push-url" "true" ] $ do
        sel "window" win [ (k, l) | (k, l, _) <- windows ]
        sel "tool" (fromMaybe "" tool) [("", "All assistants"), ("claude", "Claude Code"), ("agy", "Antigravity")]
        sel "host" (fromMaybe "" host) (("", "All machines") : [ (h, h) | h <- cfgHosts (envCfg env) ])
        sel "project" (fromMaybe "" proj) (("", "All projects") : [ (p, projName (envReg env) p) | p <- projs ])
        sel "model" (fromMaybe "" model) (("", "All models") : [ (m, m) | m <- models ])
        sel "group" grpKey [ (k, l) | (k, l, _) <- groups ]
        sel "metric" metric [("cost", "API-equivalent $"), ("tokens", "Fresh tokens")]
        noscript_ $ button_ [type_ "submit"] "Apply"
      isHistoryRestore = case T.toLower . T.strip <$> uqHxHistoryRestore of
        Nothing      -> False
        Just "false" -> False
        Just ""      -> False
        Just _       -> True
      isFragment = isJust uqHxRequest && not isHistoryRestore
  if isFragment
    then pure results
    else pure $ page "Usage" "Usage" $ do
      h1_ "AI usage"
      p_ [class_ "muted"] "Claude Code and Antigravity sessions on every machine with a collector. Dollar figures are API list-price equivalents."
      form
      results
  where
    mfilter' p m = case m of Just v | p v -> Just v; _ -> Nothing
    fieldLabel = \case
      "window" -> "Period"; "tool" -> "Assistant"; "host" -> "Machine"; "project" -> "Project"
      "model" -> "Model"; "group" -> "Break down by"; "metric" -> "Measure"; x -> x

statTiles :: Maybe Agg -> Html ()
statTiles ma = div_ [class_ "tiles"] $ do
  tile "API-equivalent cost" (maybe "$0" (fmtUsd . aCost) ma)
  tile "Sessions" (maybe "0" (commas . fromIntegral . aSessions) ma)
  tile "Model calls" (maybe "0" (commas . fromIntegral . aCalls) ma)
  tile "Fresh tokens" (maybe "0" (\a -> fmtTok (aInput a + aOutput a + aCacheWrite a)) ma)
  tile "Cache reads" (maybe "0" (fmtTok . aCacheRead) ma)
  where
    tile :: Text -> Text -> Html ()
    tile l v = div_ [class_ "tile"] $ do
      span_ [class_ "tile-l"] (toHtml l)
      span_ [class_ "tile-v"] (toHtml v)

-- | Every bucket key between two instants, in the server's local time, matching
--   SQLite's 'localtime' formatting.
bucketRange :: TZ -> GroupBy -> Int -> Int -> [Text]
bucketRange tz g from to = case g of
  GHour ->
    let start = (from `div` 3600) * 3600
    in nubOrd [ T.pack (formatTime defaultTimeLocale "%Y-%m-%d %H:00" (local t)) | t <- [start, start + 3600 .. to] ]
  _ ->
    let d0 = localDayOf tz from; d1 = localDayOf tz to
        d0' = max d0 (addDays (-730) d1) -- cap absurd ranges
    in [ T.pack (showGregorian d) | d <- [d0' .. d1] ]
  where local = utcToLocalTimeTZ tz . posixSecondsToUTCTime . fromIntegral

seriesColor :: Int -> Text
seriesColor i = "var(--series-" <> tshow (min 8 (i + 1)) <> ")"

chartCard :: [Text] -> Text -> [Text] -> [(Text, Text, Double, Int)] -> Html ()
chartCard hosts metric buckets pts = div_ [class_ "card chart"] $ do
  let val (_, _, c, t) = if metric == "cost" then c else fromIntegral t
      seriesNames = hosts <> [ s | (_, s, _, _) <- pts, s `notElem` hosts ]
      byBucket = M.fromListWith (<>) [ (b, [(s, val p)]) | p@(b, s, _, _) <- pts ]
      stackOf b = [ (s, v) | s <- seriesNames, Just v <- [lookup s =<< (M.lookup b byBucket)] ]
      totals = [ sum (map snd (stackOf b)) | b <- buckets ]
      vmax = maximum (0 : totals)
      (top, step) = niceScale vmax
      fmtV v = if metric == "cost" then fmtUsd v else fmtTok (round v)
      w = 960 :: Double; h = 240 :: Double; padL = 64; padB = 28; padT = 8
      plotW = w - padL - 8; plotH = h - padB - padT
      n = max 1 (length buckets)
      slot = plotW / fromIntegral n
      barW = min 24 (slot * 0.72)
      y v = padT + plotH - (if top <= 0 then 0 else v / top * plotH)
      labelEvery = max 1 (ceiling (fromIntegral n * 64 / plotW :: Double)) :: Int
      shortLabel b = if T.length b > 10 then T.drop 11 b else T.drop 5 b
      num :: Double -> Text
      num = T.pack . printf "%.1f"
  div_ [class_ "card-h"] $ do
    strong_ (toHtml ((if metric == "cost" then "API-equivalent cost per " else "Fresh tokens per ")
                     <> (case buckets of (b : _) | T.length b > 10 -> "hour"; _ -> "day" :: Text)))
    div_ [class_ "legend right"] $ forM_ (zip [0 ..] seriesNames) $ \(i, s) ->
      span_ [class_ "key"] $ do
        span_ [class_ "sw", attr "style" ("background:" <> seriesColor i)] ""
        toHtml s
  if vmax <= 0 then p_ [class_ "muted empty"] "No usage in this period." else
    term "svg" [ attr "viewBox" ("0 0 " <> num w <> " " <> num h), attr "role" "img"
               , attr "aria-label" "Usage over time, stacked by machine", class_ "svgchart" ] $ do
      forM_ (takeWhile (<= top + step / 2) [0, step ..]) $ \t -> do
        term "line" [ attr "x1" (num padL), attr "x2" (num (w - 8)), attr "y1" (num (y t)), attr "y2" (num (y t))
                    , class_ (if t == 0 then "axis" else "gridline") ] ("" :: Html ())
        term "text" [ attr "x" (num (padL - 8)), attr "y" (num (y t + 4)), attr "text-anchor" "end", class_ "tick" ] (toHtml (fmtV t))
      forM_ (zip [0 :: Int ..] buckets) $ \(i, b) -> do
        let cx = padL + slot * (fromIntegral i + 0.5)
            stack = stackOf b
            tipText = b <> " — " <> T.intercalate ", " [ s <> " " <> fmtV v | (s, v) <- stack ]
                      <> (if length stack > 1 then " (total " <> fmtV (sum (map snd stack)) <> ")" else "")
        term "g" [ attr "data-tip" (if null stack then b <> " — none" else tipText), class_ "bar" ] $ do
          term "rect" [ attr "x" (num (padL + slot * fromIntegral i)), attr "y" (num padT), attr "width" (num slot)
                      , attr "height" (num plotH), class_ "hit" ] ("" :: Html ())
          let segs = scanl (\acc (_, v) -> acc + v) 0 stack
              nseg = length stack
          forM_ (zip3 [0 :: Int ..] stack segs) $ \(j, (s, v), base) -> do
            let y0 = y base; y1 = y (base + v)
                gap = if j > 0 then 2 else 0
                hgt = max 0 (y0 - y1 - gap)
                idx = fromMaybe 0 (lookup s (zip seriesNames [0 ..]))
                isTop = j == nseg - 1
            when (hgt > 0) $
              term "path" [ attr "d" (barPath (cx - barW / 2) (y1) barW hgt isTop)
                          , attr "fill" (seriesColor idx) ] ("" :: Html ())
        when (i `mod` labelEvery == 0) $
          term "text" [ attr "x" (num cx), attr "y" (num (h - 8)), attr "text-anchor" "middle", class_ "tick" ] (toHtml (shortLabel b))
  where
    -- rounded data-end (4px) on top segment only, square at the baseline
    barPath :: Double -> Double -> Double -> Double -> Bool -> Text
    barPath x y0 bw hgt rounded =
      let r = if rounded then min 4 (min (bw / 2) hgt) else 0
          f = T.pack . printf "%.2f"
      in "M" <> f x <> " " <> f (y0 + hgt) <> " V" <> f (y0 + r)
         <> " Q" <> f x <> " " <> f y0 <> " " <> f (x + r) <> " " <> f y0
         <> " H" <> f (x + bw - r)
         <> " Q" <> f (x + bw) <> " " <> f y0 <> " " <> f (x + bw) <> " " <> f (y0 + r)
         <> " V" <> f (y0 + hgt) <> " Z"

-- | (axis top, tick step) with 1/2/2.5/5 × 10^k steps and ~4 ticks.
niceScale :: Double -> (Double, Double)
niceScale v
  | v <= 0 = (1, 0.25)
  | otherwise =
      let raw = v / 4
          mag = 10 ** fromIntegral (floor (logBase 10 raw) :: Int)
          step = case [ m * mag | m <- [1, 2, 2.5, 5, 10], m * mag >= raw ] of (s : _) -> s; [] -> 10 * mag
      in (step * fromIntegral (ceiling (v / step) :: Int), step)

breakdownTable :: Env -> Int -> GroupBy -> Text -> [Agg] -> Html ()
breakdownTable env now grp metric rows0 = div_ [class_ "card"] $ do
  let isTime = grp `elem` [GDay, GHour]
      rows = take 500 $ if isTime then sortOn (Down . aKey) rows0
                        else sortOn (Down . (if metric == "cost" then aCost else fromIntegral . fresh)) rows0
      fresh a = aInput a + aOutput a + aCacheWrite a
  div_ [class_ "card-h"] $ do
    strong_ "Breakdown"
    span_ [class_ "muted right"] (toHtml (tshow (length rows0) <> " rows" <> (if length rows0 > 500 then " (showing 500)" else "")))
  if null rows then p_ [class_ "muted empty"] "Nothing matches these filters." else
    div_ [class_ "scroll"] $ table_ [class_ "grid data"] $ do
      thead_ $ tr_ $ do
        th_ (toHtml (keyHeader grp))
        when (grp == GSession) $ do th_ "Project"; th_ "Models"
        th_ [class_ "num"] "Sessions"; th_ [class_ "num"] "Calls"
        th_ [class_ "num"] "Input"; th_ [class_ "num"] "Output"
        th_ [class_ "num"] "Cache write"; th_ [class_ "num"] "Cache read"
        th_ [class_ "num"] "API equiv."; th_ "Last activity"
      tbody_ $ forM_ rows $ \a -> tr_ $ do
        td_ (keyCell a)
        when (grp == GSession) $ do
          td_ (toHtml (T.intercalate ", " (map (projName reg) (T.splitOn "," (aProjects a)))))
          td_ [class_ "small"] (toHtml (T.replace "," ", " (aModels a)))
        td_ [class_ "num"] (toHtml (commas (fromIntegral (aSessions a))))
        td_ [class_ "num"] (toHtml (commas (fromIntegral (aCalls a))))
        td_ [class_ "num"] (toHtml (fmtTok (aInput a)))
        td_ [class_ "num"] (toHtml (fmtTok (aOutput a)))
        td_ [class_ "num"] (toHtml (fmtTok (aCacheWrite a)))
        td_ [class_ "num"] (toHtml (fmtTok (aCacheRead a)))
        td_ [class_ "num strong"] (toHtml (fmtUsd (aCost a)))
        td_ [class_ "muted"] (toHtml (ago now (aLast a)))
  where
    reg = envReg env
    keyHeader :: GroupBy -> Text
    keyHeader = \case
      GDay -> "Day"; GHour -> "Hour"; GModel -> "Model"; GProject -> "Project"; GHost -> "Machine"
      GTool -> "Assistant"; GSession -> "Session"; GCwd -> "Working directory"; GTotal -> ""
    keyCell a = case grp of
      GProject -> a_ [href_ ("/usage?project=" <> qv (aKey a) <> "&window=all&group=session")] $ do
        span_ [class_ "sw", attr "style" ("background:" <> projColor reg (aKey a))] ""
        toHtml (projName reg (aKey a))
      GTool -> toHtml (toolName (aKey a))
      GSession -> span_ [class_ "mono", attr "title" (aKey a)] (toHtml (T.take 8 (aKey a) <> " · " <> aHosts a <> " · started " <> ago now (aFirst a)))
      GCwd -> span_ [class_ "mono"] (toHtml (aKey a))
      _ -> toHtml (aKey a)

-- * Projects

projectsPage :: Env -> Int -> IO (Html ())
projectsPage env now = do
  let tz = envTz env
  hosts <- hostViews env
  let db = envDb env; reg = envReg env
      today = localDayOf tz now
  allP <- aggregate db emptyFilter GProject
  d30 <- aggregate db emptyFilter { fSince = now - 30 * 86400 } GProject
  byTool <- mapM (\t -> (t,) <$> aggregate db emptyFilter { fTool = Just t, fSince = now - 30 * 86400 } GProject) ["claude", "agy"]
  unassigned <- aggregate db emptyFilter { fProject = Just otherSlug } GCwd
  pure $ page "Projects" "Projects" $ do
    h1_ "Projects"
    p_ [class_ "muted"] $ do
      "Summaries and major updates from "; code_ "config/projects.json"
      ". Dates and commits come from each machine's git report and the AI session log."
    forM_ (projectTimelines tz hosts allP reg) $ \(p, tl, rs) -> do
      let slug = pSlug p
      section_ [class_ "card project", id_ slug, attr "style" ("--pc:" <> projColor reg slug)] $ do
        div_ [class_ "card-h"] $ do
          h2_ (toHtml (pName p))
          div_ [class_ "dates right"] $ do
            forM_ (tlStarted tl) $ \d -> div_ [attr "data-tip" (T.pack (formatTime defaultTimeLocale "%A, %B %-d, %Y" d))] $ do
              span_ [class_ "lbl"] "Started"
              span_ (toHtml (fmtDay today d))
            forM_ (tlUpdated tl) $ \t -> do
              let exact = tlUpdatedExact tl
                  secs = floor (utcTimeToPOSIXSeconds t) :: Int
                  fmt = if exact then "%a %b %-d, %Y · %H:%M" else "%A, %B %-d, %Y"
              div_ [attr "data-tip" (T.pack (formatTime defaultTimeLocale fmt (utcToLocalTimeTZ tz t)))] $ do
                span_ [class_ "lbl"] "Updated"
                span_ (toHtml (if exact && now - secs < 7 * 86400 then ago now secs else fmtDay today (localDayUTC tz t)))
        p_ [class_ "summary"] (toHtml (if T.null (pSummary p) then pDescription p else pSummary p))
        unless (null (pLinks p)) $ p_ [class_ "links"] $ forM_ (pLinks p) $ \l -> a_ [href_ (lnUrl l)] (toHtml (lnLabel l))
        div_ [class_ "cols"] $ do
          div_ $ do
            h3_ "Major updates"
            if null (tlUpdates tl) then p_ [class_ "muted small"] "None recorded yet." else
              ul_ [class_ "timeline"] $ forM_ (take 5 (tlUpdates tl)) $ \u -> li_ $ do
                span_ [class_ "when"] (toHtml (fmtDay today (upDate u)))
                span_ (toHtml (upText u))
          div_ $ do
            h3_ "Recent commits"
            if null (tlCommits tl) then p_ [class_ "muted small"] "No git history reported." else
              ul_ [class_ "timeline small"] $ forM_ (take 6 (tlCommits tl)) $ \(t, repo, msg) -> li_ $ do
                span_ [class_ "when"] (toHtml (fmtDay today (localDayUTC tz t)))
                span_ $ do
                  unless (T.null repo) $ span_ [class_ "chip"] (toHtml repo)
                  toHtml msg
        dl_ [class_ "meta"] $ do
          let ai = [ (t, a) | (t, rows) <- byTool, Just a <- [find ((== slug) . aKey) rows] ]
              models = filter (not . T.null) . T.splitOn "," . aModels
          dt_ "AI · 30 days"
          dd_ $ do
            if null ai then span_ [class_ "item muted"] "No sessions" else
              forM_ ai $ \(t, a) -> span_ [class_ "item"] $ do
                toHtml (toolName t <> " "); strong_ (toHtml (fmtUsd (aCost a)))
                span_ [class_ "muted"] (toHtml (" · " <> plural (aSessions a) "session" "s"))
            forM_ (find ((== slug) . aKey) d30) $ \a -> unless (null (models a)) $
              span_ [class_ "item muted", attr "data-tip" (T.intercalate "\n" (models a))]
                (toHtml (plural (length (models a)) "model" "s"))
            unless (null (pModels p)) $ span_ [class_ "item muted"] (toHtml ("local: " <> T.intercalate ", " (pModels p)))
            unless (null ai) $ a_ [class_ "item", href_ ("/usage?project=" <> qv slug <> "&window=30d&group=session")] "Sessions →"
          unless (null rs) $ do
            dt_ "Git"
            dd_ $ forM_ rs $ \(h, r) -> gitItem (length rs > 1) h r
    unless (null unassigned) $ section_ [class_ "card"] $ do
      h2_ "Unassigned working directories"
      p_ [class_ "muted"] "Sessions whose directory matches no project path. Add a path to projects.json to claim them."
      table_ [class_ "grid data"] $ do
        thead_ $ tr_ $ do th_ "Directory"; th_ [class_ "num"] "Sessions"; th_ [class_ "num"] "API equiv."; th_ "Last"
        tbody_ $ forM_ (take 40 (sortOn (Down . aCost) unassigned)) $ \a -> tr_ $ do
          td_ [class_ "mono"] (toHtml (aKey a))
          td_ [class_ "num"] (toHtml (tshow (aSessions a)))
          td_ [class_ "num"] (toHtml (fmtUsd (aCost a)))
          td_ [class_ "muted"] (toHtml (ago now (aLast a)))

-- * Hosts

hostsPage :: Env -> Int -> IO (Html ())
hostsPage env now = do
  hosts <- hostViews env
  ingests <- lastIngest (envDb env)
  pure $ page "Hosts" "Hosts" $ do
    h1_ "Machines"
    forM_ hosts $ \HostView{..} -> section_ [class_ "card", id_ hvName] $ do
      div_ [class_ "card-h"] $ do
        h2_ (toHtml hvName)
        span_ [class_ "muted right"] (toHtml ("report " <> ago now hvReceived <> maybe "" ((" · collector " <>) . snCollector) hvSnap))
      p_ [class_ "small muted"] $ toHtml $ T.intercalate " · "
        [ k <> " " <> ago now r <> " (last batch " <> tshow n <> ")" | (h, k, r, n) <- ingests, h == hvName ]
      case hvSnap of
        Nothing -> p_ [class_ "muted"] "No snapshot yet."
        Just s -> hostDetail s

hostDetail :: Snapshot -> Html ()
hostDetail Snapshot{..} = do
  unless (null snErrors) $ ul_ [class_ "alerts"] $ forM_ snErrors (li_ . toHtml)
  div_ [class_ "cols"] $ do
    forM_ snSystem $ \si -> div_ $ do
      h3_ "System"
      dl_ [class_ "kv"] $ do
        dt_ "Load"; dd_ (toHtml (T.pack (printf "%.2f on %d cores" (siLoad1 si) (siCpus si))))
        dt_ "Memory"; dd_ (toHtml (fmtBytes (siMemTotal si - siMemAvail si) <> " of " <> fmtBytes (siMemTotal si)))
        dt_ "Uptime"; dd_ (toHtml (let d = round (siUptime si / 86400) :: Int in if d == 1 then "1 day" else tshow d <> " days"))
        forM_ (siTempC si) $ \t -> do dt_ "CPU temp"; dd_ (toHtml (T.pack (printf "%.0f °C" t)))
      h3_ "Disks"
      table_ [class_ "grid data"] $ tbody_ $ forM_ (siDisks si) $ \d -> tr_ $ do
        let p = pct (dUsed d) (dTotal d)
        td_ [class_ "mono"] (toHtml (dMount d))
        td_ [class_ "meter-cell"] $ div_ [class_ "meter"] $
          span_ [class_ (if p >= 90 then "fill hot" else "fill"), attr "style" ("width:" <> tshow p <> "%")] ""
        td_ [class_ "num"] (toHtml (tshow p <> "%"))
        td_ [class_ "num muted"] (toHtml (fmtBytes (dTotal d - dUsed d) <> " free"))
    forM_ snOllama $ \o -> div_ $ do
      h3_ "Ollama"
      if not (olOk o) then p_ [class_ "muted"] "Not reachable." else do
        if null (olLoaded o) then p_ [class_ "muted"] "No model loaded." else
          table_ [class_ "grid data"] $ do
            thead_ $ tr_ $ do th_ "Loaded"; th_ [class_ "num"] "Size"; th_ [class_ "num"] "On GPU"; th_ [class_ "num"] "Context"
            tbody_ $ forM_ (olLoaded o) $ \m -> tr_ $ do
              td_ [class_ "mono"] (toHtml (omName m))
              td_ [class_ "num"] (toHtml (fmtBytes (omSize m)))
              td_ [class_ "num"] (toHtml (tshow (pct (omVram m) (omSize m)) <> "%"))
              td_ [class_ "num"] (toHtml (maybe "—" (commas . fromIntegral) (omContext m)))
        details_ $ do
          summary_ (toHtml (tshow (length (olInstalled o)) <> " installed models · " <> fmtBytes (sum (map omSize (olInstalled o)))))
          ul_ [class_ "small mono cols3"] $ forM_ (sortOn omName (olInstalled o)) $ \m ->
            li_ (toHtml (omName m <> " (" <> fmtBytes (omSize m) <> ")"))
  unless (null snServices) $ do
    h3_ "Services"
    div_ [class_ "chips"] $ forM_ snServices $ \v ->
      span_ [class_ (if svOk v then "chip" else "chip bad"), attr "title" (svDetail v)] $ do
        span_ [class_ (if svOk v then "dot ok" else "dot bad")] ""
        toHtml (svName v)
        unless (T.null (svDetail v) || svOk v) $ span_ [class_ "muted"] (toHtml (" · " <> svDetail v))
  unless (null snContainers) $ do
    h3_ "Containers"
    div_ [class_ "scroll"] $ table_ [class_ "grid data"] $ do
      thead_ $ tr_ $ do th_ "Name"; th_ "Status"; th_ "Image"
      tbody_ $ forM_ (sortOn ctName snContainers) $ \c -> tr_ $ do
        let ok = ctState c == "running" && not ("unhealthy" `T.isInfixOf` ctStatus c)
        td_ $ do span_ [class_ (if ok then "dot ok" else "dot bad")] ""; toHtml (ctName c)
        td_ (toHtml (ctStatus c))
        td_ [class_ "small mono muted"] (toHtml (T.takeWhile (/= '@') (ctImage c)))

-- * Pricing

pricingPage :: Env -> IO (Html ())
pricingPage env = do
  unpriced <- unpricedModels (envDb env)
  used <- aggregate (envDb env) emptyFilter GModel
  let spendByEntry = M.fromListWith (+)
        [ (mpId mp, aCost a)
        | a <- used
        , Just mp <- [matchModel (envPricing env) (aKey a)]
        ]
  pure $ page "Pricing" "Pricing" $ do
    h1_ "Pricing table"
    p_ [class_ "muted"] $ do
      "USD per million tokens, from "; code_ "config/pricing.json"
      ". Models match by longest id prefix. Edits apply to all stored usage on the next restart."
    unless (null unpriced) $ section_ [class_ "alerts"] $ ul_ $ forM_ unpriced $ \(m, n) ->
      li_ (toHtml ("No price for " <> m <> " (" <> commas (fromIntegral n) <> " calls, counted as $0)"))
    div_ [class_ "scroll"] $ table_ [class_ "grid data"] $ do
      thead_ $ tr_ $ do
        th_ "Model"; th_ [class_ "num"] "Input"; th_ [class_ "num"] "Output"; th_ [class_ "num"] "Cache read"
        th_ [class_ "num"] "Write 5m"; th_ [class_ "num"] "Write 1h"; th_ "Notes"; th_ [class_ "num"] "Lifetime"
      tbody_ $ forM_ (pricingModels (envPricing env)) $ \mp -> tr_ $ do
        let Rate{..} = mpBase mp
            r = T.pack . printf "$%.3g"
            spent = M.findWithDefault 0 (mpId mp) spendByEntry
        td_ $ do toHtml (mpLabel mp); br_ []; span_ [class_ "small mono muted"] (toHtml (mpMatch mp <> "*"))
        td_ [class_ "num"] (toHtml (r rInput)); td_ [class_ "num"] (toHtml (r rOutput))
        td_ [class_ "num"] (toHtml (r rCacheRead)); td_ [class_ "num"] (toHtml (r rCacheWrite5m))
        td_ [class_ "num"] (toHtml (r rCacheWrite1h))
        td_ [class_ "small"] $ do
          forM_ (mpLong mp) $ \(above, Rate li lo _ _ _) -> toHtml ("Above " <> fmtTok above <> " prompt tokens: " <> r li <> " / " <> r lo <> ". ")
          when (mpFastMult mp /= 1) $ toHtml (T.pack (printf "Fast mode ×%.0f. " (mpFastMult mp)))
          forM_ (mpNote mp) toHtml
        td_ [class_ "num"] (toHtml (if spent > 0 then fmtUsd spent else "—"))
