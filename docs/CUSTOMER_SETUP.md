# Share Prep: customer implementation guide

This guide sets up Share Prep in a locked-down account, starting from a user who has no roles or privileges. The user picks source tables, makes protected copies (zero-copy clone, masked copy or synthetic data) in a **separate protected database in the same account**, and shares that database with a **sandbox account** through a direct share.

All the SQL is in [`scripts/customer_setup.sql`](../scripts/customer_setup.sql). Replace its placeholders and run it top to bottom with an admin.

> Sample code, provided as is. Not an official Snowflake product. Try it in a non-production account first.

## Architecture

```
PROVIDER ACCOUNT                                              SANDBOX ACCOUNT
┌──────────────────────────────────────────────────────┐     ┌──────────────────┐
│ <SOURCE_DB>  (real data, read-only)                  │     │                  │
│      │  SELECT                                       │     │  DB created from │
│      ▼                                               │     │  the share       │
│ Share Prep app  ── runs as user, role SHARE_PREP_USER│     │  (read-only)     │
│      │  CLONE / CTAS masked / GENERATE_SYNTHETIC_DATA│     │                  │
│      ▼                                               │     │                  │
│ <PROTECTED_DB>.<PROTECTED_SCHEMA>  (owned by role)   │     │                  │
│      │  GRANT ... TO SHARE                           │     │                  │
│      ▼                                               │     │                  │
│ SHARE <SHARE_NAME>  ───────────────────────────────────────▶                  │
└──────────────────────────────────────────────────────┘     └──────────────────┘
```

Security properties:

- **Every statement runs as the signed-in user.** The app has no privileges of its own, and the server rebuilds all SQL from catalog metadata, so the browser never sends SQL.
- **The user can read the source but never write to it.** Write access is limited to `<PROTECTED_DB>`.
- **Only `<PROTECTED_DB>` can be shared.** A share exposes objects from the one database granted to it, so source data can't be added by mistake.
- **Every run shows its SQL first** and only executes after the user confirms.

## Roles

| Role | Purpose | Key privileges |
| --- | --- | --- |
| `SHARE_PREP_SOURCE_READER` | Read the real data | `USAGE` on the source database and schemas, `SELECT` on tables and views (current and future) |
| `SHARE_PREP_USER` | The role the user runs the app with | Inherits the reader role. `USAGE` on `<PREP_WH>`, **owns** `<PROTECTED_DB>`, `CREATE SHARE` on the account |
| `SHARE_PREP_APP_OWNER` | *Only if deployed.* Owns the application service | Deploy privileges plus the caller grants (section 7) |

`SHARE_PREP_USER` has to **own** the protected database for two reasons:

1. `GENERATE_SYNTHETIC_DATA` requires ownership of its output tables.
2. Only an object's owner, or a role holding the privilege `WITH GRANT OPTION`, can grant it to a share.

Don't define `GRANT OWNERSHIP ON FUTURE TABLES` on that database for any other role. It would silently take ownership of new tables and break both of the above.

## Privileges the app needs, by action

These map to the SQL in `lib/plan.ts` and `lib/catalog.ts`:

| App action | SQL it runs | Privilege needed |
| --- | --- | --- |
| Show context | `SELECT CURRENT_USER(), CURRENT_ROLE(), …` | none |
| List databases, schemas, tables, columns | `SHOW TERSE DATABASES/SCHEMAS`, `<db>.INFORMATION_SCHEMA.TABLES/COLUMNS` | `USAGE` on the database and schema, any privilege on each table, and a warehouse |
| Create the target schema | `CREATE SCHEMA IF NOT EXISTS` | Ownership of `<PROTECTED_DB>` (`CREATE SCHEMA`) |
| Zero-copy clone | `CREATE TABLE … CLONE`, `ALTER TABLE … DROP COLUMN` | `SELECT` on the source and `CREATE TABLE` on the target schema |
| Copy a view | `CREATE TABLE … AS SELECT` | `SELECT` on the view and `CREATE TABLE` |
| Masked copy | `CREATE TABLE … AS SELECT <masking expressions>` | `SELECT` on the source and `CREATE TABLE` |
| Synthetic data | `CREATE VIEW` (staging), `CALL SNOWFLAKE.DATA_PRIVACY.GENERATE_SYNTHETIC_DATA`, `DROP VIEW` | `SELECT` on the source, `CREATE TABLE` and `CREATE VIEW`, and ownership of the output. The procedure is available to `PUBLIC` through `SNOWFLAKE.CORE_VIEWER`. Requires Enterprise Edition or higher |
| Direct share | `CREATE SHARE`, `GRANT USAGE/SELECT … TO SHARE`, `ALTER SHARE … ADD ACCOUNTS` | `CREATE SHARE` on the account and ownership of the shared objects |
| Private or organization listing *(optional)* | `CREATE EXTERNAL LISTING`, `CREATE ORGANIZATION LISTING` | `CREATE LISTING` or `CREATE ORGANIZATION LISTING` on the account |

## Step 1: Admin setup (provider account)

Run `scripts/customer_setup.sql` sections 1–6. Each section names the admin role it needs:

1. **Roles** (`SECURITYADMIN`)
2. **Warehouse** (`SYSADMIN`)
3. **Source read grants** (`SECURITYADMIN`). For least privilege, narrow these to the schemas the user should be able to share from.
4. **Protected database** (`SYSADMIN` creates it, then transfers ownership to `SHARE_PREP_USER`)
5. **Sharing privileges** (`ACCOUNTADMIN`): `CREATE SHARE`. Listing privileges are commented out because this design doesn't need them. If this account is Business Critical and the sandbox isn't, you also need `OVERRIDE SHARE RESTRICTIONS`.
6. **Grant the role to the user** and set the user's default role and warehouse. Secondary roles are disabled so the user works with this role only.

Then run section 8 as the user to verify the setup.

## Step 2: Run the app

### Option A (recommended): run locally in Cortex Code Desktop

This needs no application service and no caller grants. The app uses the user's Snowflake CLI connection, so it can do exactly what `SHARE_PREP_USER` can do and nothing more.

The user needs:

- Cortex Code Desktop and Node.js 20+
- A connection in `~/.snowflake/connections.toml`, set as `default_connection_name` in `~/.snowflake/config.toml`, for example:

  ```toml
  [share_prep]
  account   = "<ORG>-<ACCOUNT>"
  user      = "<APP_USER>"
  authenticator = "externalbrowser"   # SSO; or key-pair per your policy
  role      = "SHARE_PREP_USER"
  warehouse = "<PREP_WH>"
  ```

- Outbound access from the laptop to the Snowflake account URL and to the npm registry (for `npm install`), or an internal npm mirror

Then, in the project folder:

```bash
npm install
npm run dev      # http://localhost:3000
```

### Option B: deploy to Snowflake (Application Service)

When deployed, the app runs with **restricted caller's rights**. It can only use those of the user's privileges that an admin has allowed through *caller grants* on the role that owns the app. Run section 7 of the script (it's commented out), then:

```bash
snow app setup --app-name share_prep
snow app deploy --verbose      # run with SHARE_PREP_APP_OWNER as the primary role
```

**Important limitation for locked-down accounts.** According to Snowflake's [high-level caller privileges](https://docs.snowflake.com/en/developer-guide/restricted-callers-rights/high-level-caller-privileges) documentation:

- Creating or altering **shares and listings** requires `CALLER FULL MANAGEMENT` on the account.
- **Granting objects to a share** also requires `CALLER FULL MANAGEMENT` on the account.

`CALLER FULL MANAGEMENT` would let the app perform any operation the caller's role can perform. Most security teams will reject it. Recommended pattern when deployed:

1. Users pick **Keep in account** delivery in the app. The app only reads the source and writes to `<PROTECTED_DB>`, which is covered by the `DATA READ`, `DATA WRITE` and `OBJECT MANAGEMENT` caller grants on that one database.
2. Sharing is set up once, outside the app, by `SHARE_PREP_USER` in a worksheet (Step 3). New tables are then added with one `GRANT SELECT … TO SHARE` each.

I haven't tested whether calling `SNOWFLAKE.DATA_PRIVACY.GENERATE_SYNTHETIC_DATA` from the deployed app needs another caller grant (for example `PROGRAM USAGE`, or a caller grant on the `SNOWFLAKE` database). Test synthetic data in the deployed app before rolling it out.

## Step 3: Share with the sandbox account

In Option A, the app does this for you: pick **Direct share**, enter `<SANDBOX_ORG>.<SANDBOX_ACCOUNT>`, review the manifest and press **Run manifest**. To do it by hand (Option B, or for review), run as `SHARE_PREP_USER`:

```sql
USE ROLE SHARE_PREP_USER;
CREATE SHARE IF NOT EXISTS <SHARE_NAME>;
GRANT USAGE ON DATABASE <PROTECTED_DB>                     TO SHARE <SHARE_NAME>;
GRANT USAGE ON SCHEMA <PROTECTED_DB>.<PROTECTED_SCHEMA>    TO SHARE <SHARE_NAME>;
GRANT SELECT ON ALL TABLES IN SCHEMA <PROTECTED_DB>.<PROTECTED_SCHEMA> TO SHARE <SHARE_NAME>;
ALTER SHARE <SHARE_NAME> ADD ACCOUNTS = <SANDBOX_ORG>.<SANDBOX_ACCOUNT>;
```

`GRANT … ON ALL TABLES` only covers tables that exist when you run it. Re-run it, or grant each new table, after every prep run.

### In the sandbox (consumer) account

The sandbox admin mounts the share and controls who can read it:

```sql
USE ROLE ACCOUNTADMIN;
CREATE DATABASE <PROTECTED_DB>_SHARED FROM SHARE <PROVIDER_ORG>.<PROVIDER_ACCOUNT>.<SHARE_NAME>;
CREATE ROLE IF NOT EXISTS SANDBOX_READER;
GRANT IMPORTED PRIVILEGES ON DATABASE <PROTECTED_DB>_SHARED TO ROLE SANDBOX_READER;
GRANT ROLE SANDBOX_READER TO USER <SANDBOX_USER>;
```

Consumers can't modify shared data, and they see changes in the provider's tables right away.

## Operational notes

- **Masked and synthetic copies are static snapshots.** Re-run the app to refresh them. Cloned tables contain **real values** for every column not excluded. The app flags columns whose names look sensitive, but those flags are name-based hints, not classification results.
- **Keep one target database per share.** A share can only expose objects from a single database.
- **Revoking access:** `REVOKE ROLE SHARE_PREP_USER FROM USER <APP_USER>;` To stop sharing, `ALTER SHARE <SHARE_NAME> REMOVE ACCOUNTS = …;` or `DROP SHARE <SHARE_NAME>;`.
- **Audit:** every step reports its query ID. The full history is in `SNOWFLAKE.ACCOUNT_USAGE.QUERY_HISTORY`, filtered on `ROLE_NAME = 'SHARE_PREP_USER'`.
