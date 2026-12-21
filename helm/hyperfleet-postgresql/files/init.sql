-- Local development only. Runs once, on first start of the PostgreSQL pod,
-- through the image's /docker-entrypoint-initdb.d hook, as the bootstrap
-- superuser connected to the `hyperfleet` database.
--
-- Desire Store roles and grants follow the Operator's local Kind setup, with fixed
-- development-only passwords.
CREATE ROLE hyperfleet LOGIN PASSWORD 'hyperfleet'
  NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS NOINHERIT;
REVOKE CONNECT, TEMPORARY ON DATABASE hyperfleet FROM PUBLIC;
GRANT CONNECT, TEMPORARY ON DATABASE hyperfleet TO hyperfleet;
ALTER SCHEMA public OWNER TO hyperfleet;

CREATE ROLE desire_store_migrate LOGIN PASSWORD 'desire_store_migrate'
  NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS NOINHERIT;
CREATE ROLE desire_store_app LOGIN PASSWORD 'desire_store_app'
  NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS NOINHERIT;
CREATE DATABASE desire_store CONNECTION LIMIT 20;
REVOKE CONNECT, TEMPORARY ON DATABASE desire_store FROM PUBLIC;
GRANT CONNECT ON DATABASE desire_store TO desire_store_migrate, desire_store_app;
GRANT TEMPORARY ON DATABASE desire_store TO desire_store_migrate;

\connect desire_store
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
CREATE SCHEMA desire_store AUTHORIZATION desire_store_migrate;
GRANT USAGE ON SCHEMA desire_store TO desire_store_app;
ALTER ROLE desire_store_app IN DATABASE desire_store SET search_path TO desire_store;
ALTER DEFAULT PRIVILEGES FOR ROLE desire_store_migrate IN SCHEMA desire_store
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO desire_store_app;
