{-# LANGUAGE QuasiQuotes #-}

-- | Tracking the same @schema.table@ in two Postgres sources, and renaming a
-- tracked table to a name another source already uses.
--
-- Before a table is tracked or renamed, its select root field name is checked against
-- the root fields already in the schema. That check has to use the name the
-- table will really get, with the source's root-field customization applied;
-- comparing the bare @<schema>_<table>@ refused a source whose prefix (or
-- namespace) keeps the names apart, while a genuine clash must still be
-- refused.
module Test.Schema.ConflictsAcrossSourcesSpec (spec) where

import Data.Aeson (Value)
import Data.List.NonEmpty qualified as NE
import Data.Text qualified as T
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
tests = do
  trackTests
  renameTests

trackTests :: SpecWith TestEnvironment
trackTests = describe "Tracking a table that is already tracked in another source" do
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

-- | Renaming a tracked table with run_sql (@ALTER TABLE ... RENAME TO@) runs
-- the same conflict check on the table's new name. Each test makes its own
-- tables: all the sources share one database, so renaming a fixture table
-- would rename it for every source at once.
--
-- To put a bare root field in the schema that the new name would hit, an
-- "occupant" @public.hasura_<name>@ is tracked in the fixture's own,
-- uncustomized source: its field is @hasura_<name>@, which is also the bare
-- name of @hasura.<name>@.
renameTests :: SpecWith TestEnvironment
renameTests = describe "Renaming a tracked table with run_sql" do
  it "succeeds when the source's root-field prefix keeps the new name apart" \testEnvironment -> do
    occupy "rn_prefixed" testEnvironment
    createAndTrack "prefixed" "rn_prefixed_old" testEnvironment

    Schema.runSQL "prefixed" "ALTER TABLE hasura.rn_prefixed_old RENAME TO rn_prefixed;" testEnvironment

    shouldReturnYaml
      testEnvironment
      ( GraphqlEngine.postGraphql
          testEnvironment
          [graphql| query { live_prefixed_hasura_rn_prefixed { id } } |]
      )
      [yaml|
        data:
          live_prefixed_hasura_rn_prefixed:
          - id: 3
      |]

  it "succeeds when the source nests its root fields under a namespace" \testEnvironment -> do
    occupy "rn_nested" testEnvironment
    createAndTrack "nested" "rn_nested_old" testEnvironment

    Schema.runSQL "nested" "ALTER TABLE hasura.rn_nested_old RENAME TO rn_nested;" testEnvironment

    shouldReturnYaml
      testEnvironment
      ( GraphqlEngine.postGraphql
          testEnvironment
          [graphql| query { nested_ns { hasura_rn_nested { id } } } |]
      )
      [yaml|
        data:
          nested_ns:
            hasura_rn_nested:
            - id: 3
      |]

  -- The table's root field comes from its custom_name, so renaming the table
  -- to that same name leaves the field as it is. The field already in the
  -- schema is the table's own, not a conflict.
  it "succeeds when a custom_name keeps the table's root field unchanged" \testEnvironment -> do
    Schema.runSQL
      "postgres"
      "CREATE TABLE hasura.rn_custom_old (id int PRIMARY KEY); INSERT INTO hasura.rn_custom_old VALUES (3);"
      testEnvironment
    GraphqlEngine.postMetadata_
      testEnvironment
      [yaml|
        type: pg_track_table
        args:
          source: postgres
          table:
            schema: hasura
            name: rn_custom_old
          configuration:
            custom_name: hasura_rn_custom
      |]

    Schema.runSQL "postgres" "ALTER TABLE hasura.rn_custom_old RENAME TO rn_custom;" testEnvironment

    shouldReturnYaml
      testEnvironment
      ( GraphqlEngine.postGraphql
          testEnvironment
          [graphql| query { hasura_rn_custom { id } } |]
      )
      [yaml|
        data:
          hasura_rn_custom:
          - id: 3
      |]

  it "still refuses a real clash, and leaves the table as it was" \testEnvironment -> do
    occupy "rn_clash" testEnvironment
    createAndTrack "clash" "rn_clash_old" testEnvironment

    shouldReturnYaml
      testEnvironment
      ( GraphqlEngine.postV2Query
          400
          testEnvironment
          [yaml|
            type: run_sql
            args:
              source: clash
              sql: ALTER TABLE hasura.rn_clash_old RENAME TO rn_clash;
          |]
      )
      [yaml|
        code: remote-schema-conflicts
        error: node hasura_rn_clash already exists in current graphql schema
        path: $
      |]

    -- the run_sql transaction rolled back: still tracked under the old name
    shouldReturnYaml
      testEnvironment
      ( GraphqlEngine.postGraphql
          testEnvironment
          [graphql| query { hasura_rn_clash_old { id } } |]
      )
      [yaml|
        data:
          hasura_rn_clash_old:
          - id: 3
      |]

-- | Track an empty @public.hasura_<name>@ in the fixture's own source, so the
-- schema has a top-level root field @hasura_<name>@.
occupy :: Text -> TestEnvironment -> IO ()
occupy name testEnvironment = do
  let occupant = "hasura_" <> name
  Schema.runSQL
    "postgres"
    (T.unpack $ "CREATE TABLE public." <> occupant <> " (id int PRIMARY KEY);")
    testEnvironment
  GraphqlEngine.postMetadata_ testEnvironment (trackTableIn "postgres" "public" occupant)

-- | Create @hasura.<name>@ holding one row (id 3) and track it in @source@.
createAndTrack :: Text -> Text -> TestEnvironment -> IO ()
createAndTrack source name testEnvironment = do
  Schema.runSQL
    (T.unpack source)
    (T.unpack $ "CREATE TABLE hasura." <> name <> " (id int PRIMARY KEY); INSERT INTO hasura." <> name <> " VALUES (3);")
    testEnvironment
  GraphqlEngine.postMetadata_ testEnvironment (trackTableIn source "hasura" name)

trackTable :: Text -> Text -> Value
trackTable source = trackTableIn source "hasura"

trackTableIn :: Text -> Text -> Text -> Value
trackTableIn source schemaName name =
  [interpolateYaml|
    type: pg_track_table
    args:
      source: #{ source }
      table:
        schema: #{ schemaName }
        name: #{ name }
  |]
