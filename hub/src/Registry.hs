-- | Project registry (config/projects.json). Paths attribute AI sessions to a
--   project by longest working-directory prefix, and tell collectors which git
--   repos to report on.
module Registry
  ( Registry(..), Project(..), Link(..), QuickLink(..), Update(..), loadRegistry, attribute, projectBySlug
  , otherSlug, homeSlug
  ) where

import Data.Aeson
import Data.List (sortOn)
import Data.Ord (Down(..))
import Data.Text (Text)
import qualified Data.Text as T
import Data.Time (Day)

data Link = Link { lnLabel :: !Text, lnUrl :: !Text }

instance FromJSON Link where
  parseJSON = withObject "Link" $ \o -> Link <$> o .: "label" <*> o .: "url"

-- | An overview shortcut. With host and container set, a status dot shows
--   that container's state from the host's last snapshot.
data QuickLink = QuickLink
  { qlLabel :: !Text, qlUrl :: !Text, qlProbe :: !(Maybe (Text, Text)) }

instance FromJSON QuickLink where
  parseJSON = withObject "QuickLink" $ \o -> do
    h <- o .:? "host"
    c <- o .:? "container"
    QuickLink <$> o .: "label" <*> o .: "url" <*> pure ((,) <$> h <*> c)

data Project = Project
  { pSlug        :: !Text
  , pName        :: !Text
  , pDescription :: !Text
  , pPaths       :: ![Text]
  , pLinks       :: ![Link]
  , pModels      :: ![Text] -- ^ local models the project runs on, for the runtime cross-ref
  , pSummary     :: !Text   -- ^ a paragraph on the whole project
  , pStarted     :: !(Maybe Day) -- ^ when work began, if earlier than git or AI history shows
  , pUpdates     :: ![Update] -- ^ hand-curated major updates, any order
  , pColor       :: !(Maybe Int) -- ^ accent 1-8 (--series-N), 0 = neutral; Nothing = by position
  , pTech        :: ![Text] -- ^ specific languages, frameworks and libraries, shown in a collapsed "Built with" list
  }

data Update = Update { upDate :: !Day, upText :: !Text }

instance FromJSON Update where
  parseJSON = withObject "Update" $ \o -> Update <$> o .: "date" <*> o .: "text"

instance FromJSON Project where
  parseJSON = withObject "Project" $ \o ->
    Project <$> o .: "slug" <*> o .: "name" <*> o .:? "description" .!= ""
            <*> o .:? "paths" .!= [] <*> o .:? "links" .!= [] <*> o .:? "models" .!= []
            <*> o .:? "summary" .!= "" <*> o .:? "started" <*> o .:? "updates" .!= []
            <*> o .:? "color" <*> o .:? "tech" .!= []

data Registry = Registry
  { regProjects :: ![Project]
  , regHome     :: !Text  -- ^ a cwd equal to this is the "home" pseudo-project
  , regQuickLinks :: ![QuickLink]
  , regIndex    :: ![(Text, Text)] -- ^ (path, slug), longest path first
  }

loadRegistry :: FilePath -> IO Registry
loadRegistry fp = eitherDecodeFileStrict fp >>= \case
  Left err -> fail ("projects: " <> err)
  Right raw -> case fromJSON raw of
    Error err -> fail ("projects: " <> err)
    Success (RegFile ps home ql) -> pure Registry
      { regProjects = ps
      , regHome = T.dropWhileEnd (== '/') home
      , regQuickLinks = ql
      , regIndex = sortOn (Down . T.length . fst)
          [ (T.dropWhileEnd (== '/') path, pSlug p) | p <- ps, path <- pPaths p ]
      }

data RegFile = RegFile [Project] Text [QuickLink]

instance FromJSON RegFile where
  parseJSON = withObject "registry" $ \o ->
    RegFile <$> o .: "projects" <*> o .:? "home" .!= "/home/user" <*> o .:? "quick_links" .!= []

otherSlug, homeSlug :: Text
otherSlug = "other"
homeSlug = "home"

-- | Map a session working directory to a project slug.
attribute :: Registry -> Maybe Text -> Text
attribute _ Nothing = otherSlug
attribute reg (Just cwd0)
  | cwd == regHome reg = homeSlug
  | otherwise = case filter (under . fst) (regIndex reg) of
      ((_, slug) : _) -> slug
      []              -> otherSlug
  where
    cwd = T.dropWhileEnd (== '/') cwd0
    under p = cwd == p || (p <> "/") `T.isPrefixOf` cwd

projectBySlug :: Registry -> Text -> Maybe Project
projectBySlug reg s = case filter ((== s) . pSlug) (regProjects reg) of
  (p : _) -> Just p
  []      -> Nothing
