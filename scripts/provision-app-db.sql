\set owner :db '_owner'
\set migrate :db '_migrate'
\set app :db '_app'
\set marker 'provision-app-db:' :db

-- The lock spans role creation and CREATE DATABASE, which cannot run in a
-- transaction. Serialize schema creation separately after switching databases.
SELECT pg_advisory_lock(hashtextextended(:'marker', 0)) \gset

SELECT EXISTS (
    SELECT FROM pg_roles
    WHERE rolname IN (:'owner', :'migrate', :'app')
      AND shobj_description(oid, 'pg_authid') IS DISTINCT FROM :'marker'
) OR EXISTS (
    SELECT FROM pg_database
    WHERE datname = :'db' AND pg_get_userbyid(datdba) <> :'owner'
) AS conflict \gset
\if :conflict
    \echo Refusing to adopt an existing database or unmanaged role
    SELECT 1 / 0;
\endif

BEGIN;
SELECT NOT EXISTS (SELECT FROM pg_roles WHERE rolname = :'owner') AS new_roles \gset
\if :new_roles
    CREATE ROLE :"owner" NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
    CREATE ROLE :"migrate" LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS
        PASSWORD :'migrate_password';
    CREATE ROLE :"app" LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS
        CONNECTION LIMIT 60 PASSWORD :'app_password';
    COMMENT ON ROLE :"owner" IS :'marker';
    COMMENT ON ROLE :"migrate" IS :'marker';
    COMMENT ON ROLE :"app" IS :'marker';

    GRANT :"owner" TO :"migrate";
    ALTER ROLE :"migrate" SET statement_timeout = '15min';
    ALTER ROLE :"migrate" SET lock_timeout = '5s';
    ALTER ROLE :"app" SET statement_timeout = '30s';
    ALTER ROLE :"app" SET lock_timeout = '5s';
\endif
COMMIT;
\unset app_password
\unset migrate_password

SELECT NOT EXISTS (SELECT FROM pg_database WHERE datname = :'db') AS new_database \gset
\if :new_database
    CREATE DATABASE :"db" OWNER :"owner" TEMPLATE template0 ALLOW_CONNECTIONS false;
\endif

SELECT NOT datallowconn AS initialize_database FROM pg_database WHERE datname = :'db' \gset
\if :initialize_database
    BEGIN;
    REVOKE CONNECT, TEMPORARY ON DATABASE :"db" FROM PUBLIC;
    GRANT CONNECT ON DATABASE :"db" TO :"app";
    ALTER ROLE :"migrate" IN DATABASE :"db" SET role TO :"owner";
    ALTER ROLE :"migrate" IN DATABASE :"db" SET search_path TO app, public;
    ALTER ROLE :"app" IN DATABASE :"db" SET search_path TO app, public;
    ALTER DATABASE :"db" ALLOW_CONNECTIONS true;
    COMMIT;
\endif

\connect :db
BEGIN;
SELECT pg_advisory_xact_lock(hashtextextended(:'marker', 0)) \gset
SELECT NOT EXISTS (SELECT FROM pg_namespace WHERE nspname = 'app') AS new_schema \gset
\if :new_schema
    REVOKE CREATE ON SCHEMA public FROM PUBLIC;
    CREATE SCHEMA app AUTHORIZATION :"owner";
    GRANT USAGE ON SCHEMA app TO :"app";
    ALTER DEFAULT PRIVILEGES FOR ROLE :"owner" IN SCHEMA app
        GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO :"app";
    ALTER DEFAULT PRIVILEGES FOR ROLE :"owner" IN SCHEMA app
        GRANT USAGE ON SEQUENCES TO :"app";
    ALTER DEFAULT PRIVILEGES FOR ROLE :"owner" REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;
    \echo Provisioned :db with :owner :migrate :app
\else
    \echo No changes for :db
\endif
COMMIT;
