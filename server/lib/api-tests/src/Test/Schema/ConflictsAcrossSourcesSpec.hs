{-# LANGUAGE QuasiQuotes #-}

-- | Tracking the same @schema.table@ in two Postgres sources.
--
-- Before a table is tracked, its select root field name is checked against
-- the root fields already in the schema. That check has to use the name the
-- table will really get, with the source's root-field customization applied;
-- comparing the bare @<schema>_<table>@ refused a source whose prefix (or
-- namespace) keeps the names apart, while a genuine clash must still be
-- refused.
module Test.Schema.ConflictsAcrossSourcesSpec (spec) where

import Data.Aeson (Value)
import Data.List.NonEmpty qualified as NE
import Harness.Backend.Postgres qualified as Postgres
import Harness.GraphqlEngine qualified as GraphqlEngine
import Harness.Quoter.Graphql (graphql)
import Harness.Quoter.Yaml (yaml)
import Harness.Quoter.Yaml.InterpolateYaml (interpolateYaml)
import Harness.Schema (Table (..), table)
import Harness.Schema qualified as Schema
import Harness.Test.Fixture qualified as Fixture
import Harness.Test.SetupAction (SetupAction (..))
import Harness.TestEnvironment (GlobalTestEnvironment, TestEnvironment)
import Harness.Yaml (shouldBeYaml, shouldReturnYaml)
import Hasura.Prelude
import Test.Hspec (SpecWith, describe, it)

spec :: SpecWith GlobalTestEnvironment
spec =
  Fixture.run
    ( NE.fromList
        [ (Fixture.fixture $ Fixture.Backend Postgres.backendTypeMetadata)
            { Fixture.setupTeardown = \(testEnvironment, _) ->
                [ Postgres.setupTablesAction schema testEnvironment,
                  extraSources testEnvironment
                ]
            }
        ]
    )
    tests

--------------------------------------------------------------------------------
-- Schema

schema :: [Schema.Table]
schema = [regions, orders]

regions :: Schema.Table
regions =
  (table "regions")
    { tableColumns =
        [ Schema.column "id" Schema.TInt,
          Schema.column "name" Schema.TStr
        ],
      tablePrimaryKey = ["id"],
      tableData = [[Schema.VInt 1, Schema.VStr "North"]]
    }

orders :: Schema.Table
orders =
  (table "orders")
    { tableColumns = [Schema.column "id" Schema.TInt],
      tablePrimaryKey = ["id"],
      tableData = [[Schema.VInt 7]]
    }

-- | Three more sources over the same database as the fixture's own source
-- (which already tracks both tables, as @hasura_regions@ / @hasura_orders@):
--
-- * @prefixed@: root fields and type names prefixed, so no clash;
-- * @nested@: root fields under a namespace, so no clash;
-- * @clash@: no customization, so its names are exactly the fixture's.
extraSources :: TestEnvironment -> SetupAction
extraSources testEnvironment =
  SetupAction
    { setupAction =
        GraphqlEngine.postMetadata_
          testEnvironment
          [interpolateYaml|
            type: bulk
            args:
            - type: pg_add_source
              args:
                name: prefixed
                configuration: #{ configuration }
                customization:
                  root_fields:
                    prefix: live_prefixed_
                  type_names:
                    prefix: live_prefixed_
            - type: pg_add_source
              args:
                name: nested
                configuration: #{ configuration }
                customization:
                  root_fields:
                    namespace: nested_ns
                  type_names:
                    prefix: nested_
            - type: pg_add_source
              args:
                name: clash
                configuration: #{ configuration }
          |],
      teardownAction = \_ ->
        for_ ["prefixed", "nested", "clash" :: Text] \source ->
          GraphqlEngine.postMetadata_
            testEnvironment
            [interpolateYaml|
              type: pg_drop_source
              args:
                name: #{ source }
                cascade: true
            |]
    }
  where
    configuration = Postgres.defaultSourceConfiguration testEnvironment

--------------------------------------------------------------------------------
-- Tests

tests :: SpecWith TestEnvironment
tests = describe "Tracking a table that is already tracked in another source" do
  it "pg_track_table succeeds when the source's root-field prefix keeps the names apart" \testEnvironment -> do
    shouldReturnYaml
      testEnvironment
      (GraphqlEngine.postMetadata testEnvironment (trackTable "prefixed" "regions"))
      [yaml| message: success |]

    shouldReturnYaml
      testEnvironment
      ( GraphqlEngine.postGraphql
          testEnvironment
          [graphql| query { live_prefixed_hasura_regions { id name } } |]
      )
      [yaml|
        data:
          live_prefixed_hasura_regions:
          - id: 1
            name: North
      |]

  it "pg_track_tables does not skip a table the source's prefix keeps apart" \testEnvironment -> do
    actual <- Schema.trackTables "prefixed" [orders] testEnvironment
    actual `shouldBeYaml` [yaml| message: success |]

    shouldReturnYaml
      testEnvironment
      ( GraphqlEngine.postGraphql
          testEnvironment
          [graphql| query { live_prefixed_hasura_orders { id } } |]
      )
      [yaml|
        data:
          live_prefixed_hasura_orders:
          - id: 7
      |]

  it "pg_track_table succeeds when the source nests its root fields under a namespace" \testEnvironment -> do
    shouldReturnYaml
      testEnvironment
      (GraphqlEngine.postMetadata testEnvironment (trackTable "nested" "regions"))
      [yaml| message: success |]

    shouldReturnYaml
      testEnvironment
      ( GraphqlEngine.postGraphql
          testEnvironment
          [graphql| query { nested_ns { hasura_regions { id } } } |]
      )
      [yaml|
        data:
          nested_ns:
            hasura_regions:
            - id: 1
      |]

  it "pg_track_table still refuses a real clash" \testEnvironment -> do
    shouldReturnYaml
      testEnvironment
      (GraphqlEngine.postMetadataWithStatus 400 testEnvironment (trackTable "clash" "regions"))
      [yaml|
        code: remote-schema-conflicts
        error: node hasura_regions already exists in current graphql schema
        path: $.args
      |]

  -- (with every table in the call refused, the call as a whole fails)
  it "pg_track_tables still refuses a real clash" \testEnvironment -> do
    shouldReturnYaml
      testEnvironment
      ( GraphqlEngine.postMetadataWithStatus
          400
          testEnvironment
          [yaml|
            type: pg_track_tables
            args:
              tables:
              - source: clash
                table:
                  schema: hasura
                  name: orders
          |]
      )
      [yaml|
        code: invalid-configuration
        error: all tables failed to track
        path: $.args
        internal:
        - code: track-table-failed
          message: node hasura_orders already exists in current graphql schema
          name: table hasura.orders in source clash
          type: table
      |]

trackTable :: Text -> Text -> Value
trackTable source name =
  [interpolateYaml|
    type: pg_track_table
    args:
      source: #{ source }
      table:
        schema: hasura
        name: #{ name }
  |]
