/* =============================================================================
   Share Prep - customer setup script (provider account)
   -----------------------------------------------------------------------------
   Creates the roles, protected database and grants a user with NO existing
   roles or privileges needs to run Share Prep, store protected copies in a
   separate database, and share them with a sandbox account.

   Before running, search and replace these placeholders:
     <SOURCE_DB>        database holding the real data (repeat section 3 per DB)
     <PREP_WH>          warehouse the app user may use (created below if new)
     <PROTECTED_DB>     separate database that holds the protected copies
     <PROTECTED_SCHEMA> schema inside <PROTECTED_DB> (e.g. SHARED)
     <SHARE_NAME>       name of the share (letters, digits, _)
     <SANDBOX_ORG>.<SANDBOX_ACCOUNT>  consumer (sandbox) account identifier
     <APP_USER>         the Snowflake user who runs the app
   Optional (deployed app only, section 7):
     <APPS_DB>.<APPS_SCHEMA>  where the application service is deployed
                              (platform default SNOWFLAKE_APPS.PUBLIC)
     <APPS_WH>          query warehouse in the deployment manifest
                        (platform default SNOWFLAKE_APPS_QUERY_WH)
   ============================================================================= */


/* -----------------------------------------------------------------------------
   1. Roles  (SECURITYADMIN)
   -------------------------------------------------------------------------- */
USE ROLE SECURITYADMIN;

-- Read-only access to the real source data. Kept separate so it can be reused
-- or replaced by an existing access role.
CREATE ROLE IF NOT EXISTS SHARE_PREP_SOURCE_READER
  COMMENT = 'Share Prep: read source tables/views to be protected';

-- Owns the protected database and the share. Granted to app users.
CREATE ROLE IF NOT EXISTS SHARE_PREP_USER
  COMMENT = 'Share Prep: create protected copies and share them';

GRANT ROLE SHARE_PREP_SOURCE_READER TO ROLE SHARE_PREP_USER;
-- Keep the hierarchy rooted under SYSADMIN so admins can manage objects.
GRANT ROLE SHARE_PREP_USER TO ROLE SYSADMIN;


/* -----------------------------------------------------------------------------
   2. Warehouse  (SYSADMIN)
   -------------------------------------------------------------------------- */
USE ROLE SYSADMIN;

CREATE WAREHOUSE IF NOT EXISTS <PREP_WH>
  WAREHOUSE_SIZE = XSMALL
  AUTO_SUSPEND = 60
  AUTO_RESUME = TRUE
  INITIALLY_SUSPENDED = TRUE
  COMMENT = 'Share Prep';

GRANT USAGE ON WAREHOUSE <PREP_WH> TO ROLE SHARE_PREP_USER;


/* -----------------------------------------------------------------------------
   3. Read access on the source data  (SECURITYADMIN, or the schema owner for
      managed-access schemas). Repeat for each source database, or narrow it
      to specific schemas (IN SCHEMA <SOURCE_DB>.<SCHEMA>) for least privilege.
   -------------------------------------------------------------------------- */
USE ROLE SECURITYADMIN;

GRANT USAGE ON DATABASE <SOURCE_DB>                      TO ROLE SHARE_PREP_SOURCE_READER;
GRANT USAGE ON ALL SCHEMAS IN DATABASE <SOURCE_DB>       TO ROLE SHARE_PREP_SOURCE_READER;
GRANT USAGE ON FUTURE SCHEMAS IN DATABASE <SOURCE_DB>    TO ROLE SHARE_PREP_SOURCE_READER;
GRANT SELECT ON ALL TABLES IN DATABASE <SOURCE_DB>       TO ROLE SHARE_PREP_SOURCE_READER;
GRANT SELECT ON FUTURE TABLES IN DATABASE <SOURCE_DB>    TO ROLE SHARE_PREP_SOURCE_READER;
GRANT SELECT ON ALL VIEWS IN DATABASE <SOURCE_DB>        TO ROLE SHARE_PREP_SOURCE_READER;
GRANT SELECT ON FUTURE VIEWS IN DATABASE <SOURCE_DB>     TO ROLE SHARE_PREP_SOURCE_READER;


/* -----------------------------------------------------------------------------
   4. Protected database  (SYSADMIN creates it, then hands ownership to
      SHARE_PREP_USER). Ownership is required because:
        - GENERATE_SYNTHETIC_DATA needs OWNERSHIP of its output tables,
        - only the owner (or a holder WITH GRANT OPTION) can grant objects to
          a share.
      The user can create schemas/tables here but nowhere else.
   -------------------------------------------------------------------------- */
USE ROLE SYSADMIN;

CREATE DATABASE IF NOT EXISTS <PROTECTED_DB>
  COMMENT = 'Share Prep: protected (cloned / masked / synthetic) copies for sharing';
CREATE SCHEMA IF NOT EXISTS <PROTECTED_DB>.<PROTECTED_SCHEMA>;

GRANT OWNERSHIP ON SCHEMA   <PROTECTED_DB>.<PROTECTED_SCHEMA> TO ROLE SHARE_PREP_USER COPY CURRENT GRANTS;
GRANT OWNERSHIP ON DATABASE <PROTECTED_DB>                    TO ROLE SHARE_PREP_USER COPY CURRENT GRANTS;

-- Do NOT add "GRANT OWNERSHIP ON FUTURE TABLES" on this database/schema to any
-- other role: it silently takes ownership away and breaks synthetic data and
-- share grants.


/* -----------------------------------------------------------------------------
   5. Sharing privileges  (ACCOUNTADMIN - only it can grant these)
   -------------------------------------------------------------------------- */
USE ROLE ACCOUNTADMIN;

-- Direct share to the sandbox account (required for this design).
GRANT CREATE SHARE ON ACCOUNT TO ROLE SHARE_PREP_USER;

-- Optional, only if users will deliver through listings instead of a share:
-- GRANT CREATE LISTING ON ACCOUNT TO ROLE SHARE_PREP_USER;               -- private listing
-- GRANT CREATE ORGANIZATION LISTING ON ACCOUNT TO ROLE SHARE_PREP_USER;  -- Internal Marketplace

-- Only if THIS account is Business Critical and the sandbox is not:
-- GRANT OVERRIDE SHARE RESTRICTIONS ON ACCOUNT TO ROLE SHARE_PREP_USER;
-- (then once per share: ALTER SHARE <SHARE_NAME> ADD ACCOUNTS = <SANDBOX_ORG>.<SANDBOX_ACCOUNT> SHARE_RESTRICTIONS = FALSE;)


/* -----------------------------------------------------------------------------
   6. Give the user access  (SECURITYADMIN / USERADMIN)
   -------------------------------------------------------------------------- */
USE ROLE SECURITYADMIN;

GRANT ROLE SHARE_PREP_USER TO USER <APP_USER>;
ALTER USER <APP_USER> SET DEFAULT_ROLE = SHARE_PREP_USER
                          DEFAULT_WAREHOUSE = <PREP_WH>
                          DEFAULT_SECONDARY_ROLES = ();   -- run with this role only


/* -----------------------------------------------------------------------------
   7. OPTIONAL - only if the app is deployed to Snowflake as an Application
      Service instead of run locally in Cortex Code Desktop.
   -------------------------------------------------------------------------- */
/*
-- 7a. Deploy/owner role (the role that deploys the app owns it forever).
USE ROLE SECURITYADMIN;
CREATE ROLE IF NOT EXISTS SHARE_PREP_APP_OWNER COMMENT = 'Share Prep: owns the application service';
GRANT ROLE SHARE_PREP_APP_OWNER TO ROLE SYSADMIN;
GRANT ROLE SHARE_PREP_APP_OWNER TO USER <DEPLOYER_USER>;

USE ROLE SYSADMIN;
GRANT USAGE ON DATABASE <APPS_DB>                                   TO ROLE SHARE_PREP_APP_OWNER;
GRANT USAGE ON SCHEMA <APPS_DB>.<APPS_SCHEMA>                       TO ROLE SHARE_PREP_APP_OWNER;
GRANT CREATE APPLICATION SERVICE ON SCHEMA <APPS_DB>.<APPS_SCHEMA>  TO ROLE SHARE_PREP_APP_OWNER;
GRANT CREATE ARTIFACT REPOSITORY ON SCHEMA <APPS_DB>.<APPS_SCHEMA>  TO ROLE SHARE_PREP_APP_OWNER;
GRANT CREATE STAGE ON SCHEMA <APPS_DB>.<APPS_SCHEMA>                TO ROLE SHARE_PREP_APP_OWNER;
GRANT USAGE ON WAREHOUSE <APPS_WH>                                  TO ROLE SHARE_PREP_APP_OWNER;
-- Only if SHOW GRANTS TO ROLE PUBLIC does not list BIND SERVICE ENDPOINT:
-- USE ROLE ACCOUNTADMIN; GRANT BIND SERVICE ENDPOINT ON ACCOUNT TO ROLE SHARE_PREP_APP_OWNER;

-- 7b. Caller grants: limit which of the USER's privileges the app may use.
--     They grant nothing by themselves; the user still needs section 1-6.
USE ROLE ACCOUNTADMIN;   -- or a role with MANAGE CALLER GRANTS
GRANT CALLER USAGE ON WAREHOUSE <PREP_WH>                               TO ROLE SHARE_PREP_APP_OWNER;
GRANT CALLER USAGE ON DATABASE <SOURCE_DB>                              TO ROLE SHARE_PREP_APP_OWNER;
GRANT INHERITED CALLER USAGE ON ALL SCHEMAS IN DATABASE <SOURCE_DB>     TO ROLE SHARE_PREP_APP_OWNER;
GRANT INHERITED CALLER SELECT ON ALL TABLES IN DATABASE <SOURCE_DB>     TO ROLE SHARE_PREP_APP_OWNER;
GRANT INHERITED CALLER SELECT ON ALL VIEWS IN DATABASE <SOURCE_DB>      TO ROLE SHARE_PREP_APP_OWNER;

GRANT CALLER DATA READ         ON DATABASE <PROTECTED_DB>               TO ROLE SHARE_PREP_APP_OWNER;
GRANT CALLER DATA WRITE        ON DATABASE <PROTECTED_DB>               TO ROLE SHARE_PREP_APP_OWNER;
GRANT CALLER OBJECT MANAGEMENT ON DATABASE <PROTECTED_DB>               TO ROLE SHARE_PREP_APP_OWNER;

-- Creating shares and granting objects to shares from inside the app requires
-- CALLER FULL MANAGEMENT on the account. Most locked-down environments should
-- NOT grant this; run the share steps outside the app instead (see guide).
-- GRANT CALLER FULL MANAGEMENT ON ACCOUNT TO ROLE SHARE_PREP_APP_OWNER;

SHOW CALLER GRANTS TO ROLE SHARE_PREP_APP_OWNER;

-- 7c. Let app users open the app (after the first deploy).
USE ROLE SHARE_PREP_APP_OWNER;
GRANT USAGE ON APPLICATION SERVICE <APPS_DB>.<APPS_SCHEMA>.SHARE_PREP TO ROLE SHARE_PREP_USER;
*/


/* -----------------------------------------------------------------------------
   8. Verify  (run as the app user)
   -------------------------------------------------------------------------- */
-- USE ROLE SHARE_PREP_USER;
-- USE WAREHOUSE <PREP_WH>;
-- SHOW GRANTS TO ROLE SHARE_PREP_USER;
-- SELECT COUNT(*) FROM <SOURCE_DB>.INFORMATION_SCHEMA.TABLES;
-- CREATE TABLE <PROTECTED_DB>.<PROTECTED_SCHEMA>.SETUP_CHECK (X INT); DROP TABLE <PROTECTED_DB>.<PROTECTED_SCHEMA>.SETUP_CHECK;
