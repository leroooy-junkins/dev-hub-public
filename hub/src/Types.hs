-- | Wire types shared by the ingest API and the pages.
--   Parsers are deliberately tolerant (missing fields default) so a collector
--   running an older or newer version never gets its whole batch rejected.
module Types where

import Data.Aeson
import Data.Text (Text)
import Data.Time (UTCTime)

-- * Usage ingest

data UsageEvent = UsageEvent
  { ueId           :: !Text
  , ueSession      :: !Text
  , ueTs           :: !UTCTime
  , ueModel        :: !Text
  , ueProject      :: !(Maybe Text) -- ^ working directory the session ran in
  , ueApp          :: !(Maybe Text)
  , ueSpeed        :: !(Maybe Text) -- ^ "fast" for Claude fast mode
  , ueInput        :: !Int
  , ueOutput       :: !Int
  , ueCacheRead    :: !Int
  , ueCacheWrite5m :: !Int
  , ueCacheWrite1h :: !Int
  , ueThinking     :: !Int
  } deriving stock Show

instance FromJSON UsageEvent where
  parseJSON = withObject "UsageEvent" $ \o -> do
    ueId           <- o .: "id"
    ueSession      <- o .: "session"
    ueTs           <- o .: "ts"
    ueModel        <- o .:? "model" .!= "unknown"
    ueProject      <- o .:? "project"
    ueApp          <- o .:? "app"
    ueSpeed        <- o .:? "speed"
    ueInput        <- o .:? "input" .!= 0
    ueOutput       <- o .:? "output" .!= 0
    ueCacheRead    <- o .:? "cache_read" .!= 0
    ueCacheWrite5m <- o .:? "cache_write_5m" .!= 0
    ueCacheWrite1h <- o .:? "cache_write_1h" .!= 0
    ueThinking     <- o .:? "thinking" .!= 0
    pure UsageEvent{..}

data UsageBatch = UsageBatch
  { ubHost   :: !Text
  , ubTool   :: !Text -- ^ "claude" | "agy"
  , ubEvents :: ![UsageEvent]
  , ubSkipped :: !Int -- ^ events that failed to parse; dropped so one bad line can't block the batch
  }

instance FromJSON UsageBatch where
  parseJSON = withObject "UsageBatch" $ \o -> do
    parsed <- map fromJSON <$> (o .:? "events" .!= ([] :: [Value]))
    UsageBatch <$> o .: "host" <*> o .: "tool"
      <*> pure [ e | Success e <- parsed ] <*> pure (length [ () | Error _ <- parsed ])

newtype IngestResult = IngestResult Int

instance ToJSON IngestResult where
  toJSON (IngestResult n) = object ["accepted" .= n]

-- * Host snapshots (stored raw, decoded for rendering)

data Disk = Disk { dMount :: !Text, dTotal :: !Integer, dUsed :: !Integer }

instance FromJSON Disk where
  parseJSON = withObject "Disk" $ \o ->
    Disk <$> o .: "mount" <*> o .:? "total" .!= 0 <*> o .:? "used" .!= 0

data SysInfo = SysInfo
  { siLoad1    :: !Double
  , siCpus     :: !Int
  , siMemTotal :: !Integer
  , siMemAvail :: !Integer
  , siUptime   :: !Double
  , siTempC    :: !(Maybe Double)
  , siDisks    :: ![Disk]
  }

instance FromJSON SysInfo where
  parseJSON = withObject "SysInfo" $ \o ->
    SysInfo <$> o .:? "load1" .!= 0 <*> o .:? "cpus" .!= 1
            <*> o .:? "mem_total" .!= 0 <*> o .:? "mem_avail" .!= 0
            <*> o .:? "uptime" .!= 0 <*> o .:? "temp_c" <*> o .:? "disks" .!= []

data OModel = OModel
  { omName :: !Text, omSize :: !Integer, omVram :: !Integer
  , omContext :: !(Maybe Int), omExpires :: !(Maybe Text) }

instance FromJSON OModel where
  parseJSON = withObject "OModel" $ \o ->
    OModel <$> o .: "name" <*> o .:? "size" .!= 0 <*> o .:? "size_vram" .!= 0
           <*> o .:? "context_length" <*> o .:? "expires_at"

data Ollama = Ollama { olOk :: !Bool, olLoaded :: ![OModel], olInstalled :: ![OModel] }

instance FromJSON Ollama where
  parseJSON = withObject "Ollama" $ \o ->
    Ollama <$> o .:? "ok" .!= False <*> o .:? "loaded" .!= [] <*> o .:? "installed" .!= []

data Service = Service { svName :: !Text, svOk :: !Bool, svDetail :: !Text }

instance FromJSON Service where
  parseJSON = withObject "Service" $ \o ->
    Service <$> o .: "name" <*> o .:? "ok" .!= False <*> o .:? "detail" .!= ""

data Container = Container
  { ctName :: !Text, ctImage :: !Text, ctState :: !Text, ctStatus :: !Text }

instance FromJSON Container where
  parseJSON = withObject "Container" $ \o ->
    Container <$> o .: "name" <*> o .:? "image" .!= "" <*> o .:? "state" .!= ""
              <*> o .:? "status" .!= ""

data RepoStatus = RepoStatus
  { rsSlug       :: !Text
  , rsPath       :: !Text
  , rsBranch     :: !Text
  , rsDirty      :: !Int
  , rsAhead      :: !(Maybe Int) -- ^ Nothing = no upstream
  , rsBehind     :: !(Maybe Int)
  , rsRemote     :: !(Maybe Text)
  , rsLastCommit :: !(Maybe UTCTime)
  , rsLastMsg    :: !Text
  , rsBranches   :: ![Text]
  , rsUnmerged   :: ![Text] -- ^ local branches not merged into the current one
  , rsFirstCommit :: !(Maybe UTCTime)
  , rsRecent     :: ![Commit] -- ^ newest first, merges excluded
  }

data Commit = Commit { cmTs :: !UTCTime, cmMsg :: !Text }

instance FromJSON Commit where
  parseJSON = withObject "Commit" $ \o -> Commit <$> o .: "ts" <*> o .:? "msg" .!= ""

instance FromJSON RepoStatus where
  parseJSON = withObject "RepoStatus" $ \o ->
    RepoStatus <$> o .: "slug" <*> o .: "path" <*> o .:? "branch" .!= "?"
               <*> o .:? "dirty" .!= 0 <*> o .:? "ahead" <*> o .:? "behind"
               <*> o .:? "remote" <*> o .:? "last_commit_ts" <*> o .:? "last_commit_msg" .!= ""
               <*> o .:? "branches" .!= [] <*> o .:? "unmerged" .!= []
               <*> o .:? "first_commit_ts" <*> o .:? "recent" .!= []

data Snapshot = Snapshot
  { snHost       :: !Text
  , snTs         :: !UTCTime
  , snCollector  :: !Text
  , snSystem     :: !(Maybe SysInfo)
  , snOllama     :: !(Maybe Ollama)
  , snServices   :: ![Service]
  , snContainers :: ![Container]
  , snRepos      :: ![RepoStatus]
  , snErrors     :: ![Text] -- ^ collector-side problems worth surfacing
  }

instance FromJSON Snapshot where
  parseJSON = withObject "Snapshot" $ \o ->
    Snapshot <$> o .: "host" <*> o .: "ts" <*> o .:? "collector_version" .!= "?"
             <*> o .:? "system" <*> o .:? "ollama"
             <*> o .:? "services" .!= [] <*> o .:? "containers" .!= []
             <*> o .:? "repos" .!= [] <*> o .:? "errors" .!= []
