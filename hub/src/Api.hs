-- | The whole HTTP surface. Pages are read-only GETs; the only writes are
--   collector ingests, authenticated with a per-host bearer token.
module Api (API, api) where

import Data.Aeson (Value)
import Data.Proxy (Proxy(..))
import Data.Text (Text)
import Html (HTML)
import Lucid (Html)
import Servant.API
import Types

type Auth = Header "Authorization" Text

type API =
       Get '[HTML] (Html ())
  :<|> "usage" :> Header "HX-Request" Text :> Header "HX-History-Restore-Request" Text
         :> QueryParam "tool" Text :> QueryParam "host" Text :> QueryParam "window" Text
         :> QueryParam "group" Text :> QueryParam "project" Text :> QueryParam "model" Text
         :> QueryParam "metric" Text :> Get '[HTML] (Html ())
  :<|> "projects" :> Get '[HTML] (Html ())
  :<|> "hosts" :> Get '[HTML] (Html ())
  :<|> "pricing" :> Get '[HTML] (Html ())
  :<|> "api" :> "v1" :> "usage" :> Auth :> ReqBody '[JSON] UsageBatch :> Post '[JSON] IngestResult
  :<|> "api" :> "v1" :> "snapshot" :> Auth :> ReqBody '[JSON] Value :> Post '[JSON] IngestResult
  :<|> "api" :> "v1" :> "registry" :> Auth :> Get '[JSON] Value
  :<|> "healthz" :> Get '[PlainText] Text
  :<|> "static" :> Raw

api :: Proxy API
api = Proxy
