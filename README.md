# Salesforce Org Incremental Backup & Self-Healing Restore Toolkit

[![Bash](https://img.shields.io/badge/Shell-Bash%203.2%2B%20%2F%205.x-4EAA25?logo=gnu-bash&logoColor=white)](#table-of-contents)
[![Salesforce CLI](https://img.shields.io/badge/Salesforce%20CLI-sf%20v2%20(API%20v68.0)-00A1E0?logo=salesforce&logoColor=white)](#table-of-contents)
[![Python](https://img.shields.io/badge/Python-3.8%2B-3776AB?logo=python&logoColor=white)](#table-of-contents)
[![Idempotent](https://img.shields.io/badge/Execution-Idempotent%20%26%20Hardened-success)](#table-of-contents)

Production-hardened, strictly idempotent Bash + Python automation suite for **all-inclusive incremental backup** (`sf_org_backup.sh`) and **self-healing, dependency-ordered restoration** (`sf_org_restore.sh`) of Salesforce Developer Edition, Trailhead, and ephemeral Agentforce Builder playgrounds.

---

## Synopsis

### Salesforce Playground Backup & Restore Scripts

A lightweight, reusable set of Salesforce CLI (sf) scripts designed to back up and restore data across any Trailhead Playground, Scratch Org, or Developer Edition environment. Instead of manually recreating test records every time a playground expires, use these scripts to export relational data via SOQL and re-seed a fresh org in seconds.

### How It Works:
- **Backup Script:** Queries standard and custom objects (preserving parent-child relationships) using sf data commands and saves the output locally.
- **Restore Script: Imports and maps the exported records into a target org, automatically resolving lookup relationships so your data stays intact.
- **Org-Agnostic:** Built to work with any target org alias (--target-org), making it easy to migrate test data between expired and newly spun-up playgrounds.

---

## Table of Contents

- [1. Synopsis & Problem Statement](#1-synopsis--problem-statement)
- [2. Architecture Overview (ASCII & Mermaid)](#2-architecture-overview-ascii--mermaid)
- [3. Inner Workings: `sf_org_backup.sh`](#3-inner-workings-sf_org_backupsh)
- [4. Inner Workings: `sf_org_restore.sh`](#4-inner-workings-sf_org_restoresh)
- [5. Caveats, Limitations & Post-Restore Manual UI Steps](#5-caveats-limitations--post-restore-manual-ui-steps)
- [6. Summary Reference, Usage & Troubleshooting Matrix](#6-summary-reference-usage--troubleshooting-matrix)
- [7. Example Run](#7-example-run)

---

## 1. Synopsis & Problem Statement

Ephemeral Salesforce playgrounds (such as **Agentforce Builder**, **Data 360**, and **Trailhead** Developer Edition orgs) automatically expire and purge all data and customizations after a short window. Standard Salesforce UI tools leave critical gaps when trying to preserve and rebuild these environments:

| Built-In Salesforce Mechanism | What It Captures | Why It Fails for Ephemeral Playgrounds |
| :--- | :--- | :--- |
| **Setup -> Data Export (UI)** | CSV dumps of database records | Exports **zero** metadata (no Agentforce agents, `.agent` scripts, Flows, Apex, LWCs, or Experience Sites). |
| **Change Sets / Sandboxes** | Metadata between linked orgs | **Unavailable** in standalone Developer Edition and Trailhead playgrounds. |
| **Naive `sf project retrieve`** | Basic DX project metadata | Crashes with Node.js V8 `JavaScript heap out of memory` on full-org retrieves, omits standard object custom fields unless explicitly enumerated, and hits Salesforce's **200-row limit** on `FIELDS(ALL)` data queries. |

### How This Toolkit Solves It
1. **[`sf_org_backup.sh`](./sf_org_backup.sh)** performs a **true incremental, watermark-driven backup** of both metadata (Agentforce definitions, `.agent` Agent Scripts, Topics, Actions, Prompt Templates, Flows, Apex, LWCs, LWR/Aura Experience Sites, custom & standard object schemas, layouts, permission sets) and unlimited database rows (bypassing the 200-row SOQL cap), packaging everything into a deterministic folder and compressed `.tar.gz` archive.
2. **[`sf_org_restore.sh`](./sf_org_restore.sh)** acts as a **state-aware, self-healing orchestrator** that verifies both local CLI credentials and live remote API reachability, short-circuits safely if the org is still alive, purges stale local sessions if the remote playground expired, authenticates a replacement org with strict username/URL verification, deploys metadata, assigns permission sets, and topologically sorts JSON records for parent-to-child database import.

[⬆️ Back to Table of Contents](#table-of-contents)

---

## 2. Architecture Overview (ASCII & Mermaid)

### End-to-End Lifecycle Diagram (ASCII)

```text
+-----------------------------------------------------------------------------------+
|                        SOURCE SALESFORCE PLAYGROUND (LIVE)                        |
|  [Agentforce Agents / .agent]  [Apex / LWC / Flows]  [LWR Sites]  [sObject Rows]  |
+-----------------------------------------+-----------------------------------------+
                                          |
                                          | (1) sf_org_backup.sh <alias> [dir] [--full]
                                          |     - Temp 16GB NODE_OPTIONS via trap
                                          |     - SourceMember RevisionCounter delta
                                          |     - SystemModstamp + IsDeleted delta
                                          v
+-----------------------------------------------------------------------------------+
|                     LOCAL DETERMINISTIC BACKUP ARTIFACTS                          |
|  <base_dir>/<alias>/                                                              |
|   ├── ORG_METADATA.json     (orgId, username, instanceUrl, watermarks)            |
|   ├── RESTORE_CHECKLIST.md  (manual Setup toggles, packages, exact row counts)    |
|   ├── sfdx-project.json     (portable DX project config)                          |
|   ├── force-app/            (all Agentforce, code, site & schema metadata)        |
|   └── data/                                                                       |
|        ├── json/*.json      (relational Salesforce Tree JSON for re-import)       |
|        └── csv/*.csv        (flat spreadsheets for human inspection)              |
|  <base_dir>/<alias>.tar.gz  (atomic compressed snapshot)                          |
+-----------------------------------------+-----------------------------------------+
                                          |
                                          | (2) sf_org_restore.sh --backup <path> --alias <alias>
                                          |     - Local + Remote heartbeat check
                                          |     - Short-circuits (exit 0) if active
                                          |     - Self-heals stale local auth if expired
                                          v
+-----------------------------------------------------------------------------------+
|                     REPLACEMENT SALESFORCE PLAYGROUND (NEW)                       |
|  [1. Browser OAuth + Identity Check] -> [2. Metadata Deploy] -> [3. PermSets]     |
|  -> [4. Kahn Topological Sort: Parents First -> Children Last (sf data import)]   |
+-----------------------------------------------------------------------------------+
```

### Control Flow & Decision Logic (Mermaid)

```mermaid
flowchart TD
    subgraph BackupFlow["sf_org_backup.sh (Incremental & Full)"]
        B0["Start: Capture ORIG_NODE_OPTIONS & set 16GB heap"] --> B1["Pre-flight: Verify sf, python3 & org auth"]
        B1 --> B2{"--full passed OR
no prior backup?"}
        B2 -- Yes --> B3["Wipe backup dir & run full metadata + table export"]
        B2 -- No --> B4["Load watermarks from ORG_METADATA.json"]
        B4 --> B5["Tooling API: Query SourceMember > lastSourceRevision"]
        B5 --> B6["Data API: Query SystemModstamp > lastBackupTimestamp
& IsDeleted = true ALL ROWS"]
        B6 --> B7["Merge deltas into existing JSON & CSV files"]
        B3 --> B8["Write ORG_METADATA.json & RESTORE_CHECKLIST.md"]
        B7 --> B8
        B8 --> B9["Rebuild <alias>.tar.gz & restore NODE_OPTIONS"]
    end

    subgraph RestoreFlow["sf_org_restore.sh (Self-Healing Guard)"]
        R0["Start: Extract/resolve backup & auto-discover URL/User"] --> R1{"Local auth exists
AND Remote API alive
AND Identity matches?"}
        R1 -- Yes --> R2["Short-circuit safely (exit 0): Nothing to do"]
        R1 -- No --> R3{"Stale local auth
or alias exists?"}
        R3 -- Yes --> R4["Purge stale local session (logout + alias unset)"]
        R3 -- No --> R5["Launch sf org login web & verify exact username/URL"]
        R4 --> R5
        R5 --> R6{"--dry-run?"}
        R6 -- Yes --> R7["Run --dry-run deploy & print parent-to-child preview"]
        R6 -- No --> R8["Deploy force-app -> Auto-assign PermSets -> Import JSONs"]
    end
```

[⬆️ Back to Table of Contents](#table-of-contents)

---

## 3. Inner Workings: `sf_org_backup.sh`

`sf_org_backup.sh` is engineered to eliminate manual CLI maintenance, prevent V8 memory crashes, and minimize network round-trips across repeated runs.

### Step-by-Step Execution Pipeline

1. **Idempotent Environment State Trap (`cleanup`)**
   - Before modifying `NODE_OPTIONS`, the script checks `${NODE_OPTIONS+x}` to record whether the variable was previously defined and preserves its exact value.
   - It exports `NODE_OPTIONS="--max-old-space-size=16384"` (16 GB) strictly for the duration of the script and registers `trap cleanup EXIT INT TERM` to delete temporary `/tmp/sf_backup_XXXXXX` files and restore or `unset NODE_OPTIONS` upon exit—even if interrupted with `Ctrl+C`.
2. **Pre-Flight Validation & Identity Capture**
   - Verifies `sf` and `python3` binaries are available in `PATH`.
   - Executes `sf org display --target-org "${ORG_ALIAS}" --json` into a temporary file (avoiding stdin/stdout buffer collisions) and extracts `id`, `username`, `instanceUrl`, and `apiVersion`.
3. **Deterministic Workspace & Watermark Resolution**
   - Operates on `<base_dir>/<safe_org_name>` with no timestamps so directory paths remain stable across runs and Git/cloud sync tools.
   - Captures `RUN_START_UTC` *before* issuing queries so any record modified while the backup is running will be caught on the next incremental run.
   - Queries the Tooling API (`SELECT MAX(RevisionCounter) maxRev FROM SourceMember`) to determine the org's current metadata revision watermark.
4. **Metadata Sync (Incremental Delta vs. Full Retrieve)**
   - **Full Mode (`--full` or initial run):** Dynamically enumerates every standard object via `sf sobject list --sobject standard` (so custom fields on `Contact`, `Account`, `Case`, `MessagingSession`, etc. are never missed) and combines them with a curated array of 32 metadata types (`AiAgentDefinition`, `AiAgentDefinitionVersion`, `AiAuthoringBundle`, `GenAiPlannerBundle`, `GenAiPlugin`, `GenAiFunction`, `GenAiPromptTemplate`, `ApexClass`, `LightningComponentBundle`, `Flow`, `DigitalExperienceBundle`, etc.).
   - **Incremental Mode (Default on subsequent runs):** Compares `CURRENT_MAX_REV` against `lastSourceRevision` in `ORG_METADATA.json`. If unchanged, metadata retrieval is skipped in `0ms`. Otherwise, it queries `SourceMember WHERE RevisionCounter > ${PREV_REVISION}`, normalizes sub-object types (`CustomField`, `ValidationRule`, `ListView`, `RecordType`, `CompactLayout`, `WebLink`) to their parent `CustomObject:<ObjectName>`, and retrieves only changed components.
   - **Legacy Upgrade Path:** If an existing `force-app/` directory is present without `ORG_METADATA.json`, it runs an in-place `sf project retrieve start --source-dir force-app` and generates `ORG_METADATA.json` without wiping existing files.
5. **Unlimited-Row Incremental Data Sync (`SystemModstamp` + `IsDeleted`)**
   - Uses `sf sobject describe` + Python to resolve all queryable scalar fields per object—filtering out compound/binary types (`address`, `location`, `base64`)—so queries use explicit column lists (`SELECT f1, f2... FROM Obj`) and bypass Salesforce's **200-row `FIELDS(ALL)` limit**.
   - On incremental runs, queries `SystemModstamp > ${PREV_TIMESTAMP}` for upserts and `IsDeleted = true AND SystemModstamp > ${PREV_TIMESTAMP} ALL ROWS` for hard/soft deletions, merging deltas in place by Salesforce `Id` into both `data/json/<Obj>.json` and `data/csv/<Obj>.csv`.
6. **Manifest, Audit Checklist & Atomic Archive**
   - Writes updated watermarks into `ORG_METADATA.json`, refreshes `RESTORE_CHECKLIST.md` with installed packages and exact local CSV row counts, deletes any prior `<alias>.tar.gz`, and creates a fresh compressed archive.

[⬆️ Back to Table of Contents](#table-of-contents)

---

## 4. Inner Workings: `sf_org_restore.sh`

`sf_org_restore.sh` is designed as a **zero-risk recovery gatekeeper** that prevents accidental overwrites of live orgs while automating full reconstruction when a playground expires.

### Step-by-Step Execution Pipeline

1. **Workspace Extraction & 3-Tier Connection Auto-Discovery**
   - Accepts either an uncompressed backup directory or a `.tar.gz` archive (extracting archives into `/tmp/sf_restore_XXXXXX` with automatic cleanup on exit).
   - Resolves `--instance-url` and `--username` using strict precedence:
     1. **Explicit CLI flags** (`--instance-url` / `--username`) — *Highest priority (used when migrating to a newly provisioned playground URL/user)*.
     2. **Cheatsheet lookup** (`~/.cheatsheets/Playground.md` or `--cheatsheet <path>`) — Parses Markdown blocks matching the target alias or username.
     3. **Backup manifest** (`ORG_METADATA.json` inside the backup) — *Fallback for verifying or re-targeting the original org*.
   - Validates URL syntax (`^https://[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$`) and email-formatted Salesforce usernames using bash regex variables compatible with both macOS Bash 3.2 and Bash 5.x.
2. **Synchronized Local + Remote Org State Guard**
   - Inspects local CLI authentication (`sf org display`) and alias mappings (`sf alias list`), then executes a live REST API heartbeat (`SELECT Id FROM Organization LIMIT 1`).
   - Enforces three deterministic state transitions:
     - **Active & Matching (`LOCAL_FOUND` + `REMOTE_ALIVE` + `IDENTITY_MATCH`):** Logs the Org ID, Username, and Instance URL and **short-circuits safely (`exit 0`)** with zero mutations unless `--force` is explicitly passed.
     - **Stale Local / Expired Remote / Identity Mismatch:** Automatically executes `sf org logout --no-prompt` and `sf alias unset` to purge dead local state before re-authenticating.
     - **Missing Local & Remote:** Proceeds cleanly to fresh authentication.
3. **Synchronous Browser OAuth & Post-Login Identity Verification**
   - Runs `sf org login web --instance-url "${RESOLVED_URL}" --alias "${TARGET_ORG}"` in the foreground, pausing execution while you complete browser login and click **Allow**.
   - Immediately inspects the authenticated session (`sf org display --json`). If you accidentally logged into a different browser session whose username does not match `--username`, the script **logs out, unsets the alias, and aborts** to prevent deploying into the wrong org.
4. **Metadata Deployment & Automatic Permission Set Assignment**
   - Runs `sf project deploy start --source-dir force-app` (supporting `--dry-run` for validation-only checks).
   - Iterates over `force-app/main/default/permissionsets/*.permissionset-meta.xml` and automatically assigns each deployed Permission Set (`sf org assign permset`) to the target user.
5. **Topological Parent-to-Child Data Import (Kahn's Algorithm)**
   - Scans all non-empty files in `data/json/*.json`, inspects `@referenceId` links and 15/18-character Salesforce ID prefixes across fields to build a directed dependency graph, and runs **Kahn's topological sort** (seeded with standard CRM priority: `Account` -> `Contact` -> `Lead` -> `Opportunity` -> `Case` -> `Task` -> `Event` -> `MessagingSession` -> custom parents -> custom children such as `Credit__c`).
   - Imports each JSON file sequentially via `sf data import tree` so parent records exist before child lookups are resolved.

[⬆️ Back to Table of Contents](#table-of-contents)

---

## 5. Caveats, Limitations & Post-Restore Manual UI Steps

Because of Salesforce Metadata API and platform security boundaries, **no CLI script can export or automate 100% of an org's state**. Review these caveats and complete the post-restore UI checklist whenever rebuilding a playground from scratch.

### What Neither Script Automates

| Category | Limitation / Behavior | How to Handle It |
| :--- | :--- | :--- |
| **Org-Wide Feature Toggles** | **Einstein Generative AI**, **Agentforce**, **Data 360 (Data Cloud)**, and **Digital Experiences** cannot be turned on via Metadata API—deploying `AiAgentDefinition` or `DigitalExperienceBundle` before enabling these toggles will fail. | Toggle these features **ON** in Setup before running `sf_org_restore.sh` (or run with `--skip-data` first, toggle features, and re-run). |
| **Managed / AppExchange Packages** | Installed packages (`sf package installed list`) export only metadata references, not the package binaries themselves. | Install any packages listed in Section 2 of `RESTORE_CHECKLIST.md` before deploying dependent metadata. |
| **Secrets & Credentials** | Salesforce strips passwords, API keys, and OAuth tokens from `NamedCredential` and `ExternalCredential` XML files on retrieve. | Re-enter client secrets/passwords manually in **Setup -> Named Credentials** after restore. |
| **Cross-File Lookup ID Remapping** | Because `sf_org_backup.sh` exports each object into a separate `<Object>.json` file, newly inserted parent records in a fresh org receive new 18-character Salesforce `Id`s, which can cause child lookup fields (`Contact__c`, `Booking__c`) to fail or require remapping if not bundled in a single relational `plan.json`. | Review any `[WARN] Import reported warnings/errors` lines during Step 6 of restore, or inspect `data/csv/*.csv` to re-link child lookup IDs via Data Loader / `sf data update record`. |
| **Data 360 Streams & Search Indexes** | Unstructured Data Cloud ingestion streams, vector search indexes, and uploaded RAG PDFs are runtime data artifacts rather than standard `CustomObject` rows. | Re-upload grounding PDFs and rebuild Search Indexes in **Data Cloud / Einstein Studio** after restore. |
| **Agent Activation State** | Deployed Agentforce agents (`AiAgentDefinitionVersion`) arrive in **Inactive / Draft** status. | Agents must be explicitly activated in **Agentforce Builder** before they respond in Experience Sites or Service channels. |

### Post-Restore Manual UI Checklist (Salesforce Setup)

After `sf_org_restore.sh` completes on a brand-new playground, perform these steps in the browser UI:

1. **Enable Einstein & Agentforce**
   - Navigate to **Setup -> Einstein Setup** -> Toggle **Turn on Einstein** to **On** (refresh browser if prompted).
   - Navigate to **Setup -> Agentforce Agents** (or **Einstein Copilot**) -> Toggle **Agentforce** to **On**.
2. **Enable & Publish Digital Experiences (Coral Cloud / Coral Cloud Resorts Sites)**
   - Navigate to **Setup -> Digital Experiences -> Settings** -> Check **Enable Digital Experiences** and register your domain.
   - Open **Setup -> Digital Experiences -> All Sites**, click **Builder** next to `Coral Cloud` and `Coral Cloud Resorts`, verify site pages load, and click **Publish**.
3. **Re-Enter Named Credential / External Credential Secrets**
   - Navigate to **Setup -> Named Credentials**, open any deployed external service credentials, and re-enter the API keys or OAuth client secrets.
4. **Activate Your Agentforce Agent(s)**
   - Open **Setup -> Agentforce Agents**, select your restored agent (e.g., *Coral Cloud Experience Agent*), click **Open in Builder**, verify Topics and Actions are linked, and click **Activate**.

[⬆️ Back to Table of Contents](#table-of-contents)

---

## 6. Summary Reference, Usage & Troubleshooting Matrix

### Script Summary Matrix

| Script | Primary Purpose | Artifacts Produced | Standard Execution Commands |
| :--- | :--- | :--- | :--- |
| **`sf_org_backup.sh`** | Idempotent, watermark-driven incremental (or `--full`) backup of all Agentforce, code, site, schema metadata, and unlimited table rows. | • `<dir>/<alias>/ORG_METADATA.json`<br>• `<dir>/<alias>/RESTORE_CHECKLIST.md`<br>• `<dir>/<alias>/sfdx-project.json`<br>• `<dir>/<alias>/force-app/...`<br>• `<dir>/<alias>/data/json/*.json`<br>• `<dir>/<alias>/data/csv/*.csv`<br>• `<dir>/<alias>.tar.gz` | **Incremental (Default):**<br>`./sf_org_backup.sh coral-cloud ~/SF_Backups`<br><br>**Clean Full Rebuild:**<br>`./sf_org_backup.sh coral-cloud ~/SF_Backups --full` |
| **`sf_org_restore.sh`** | State-aware, self-healing restore with local+remote sync guard, auto-discovery (`Playground.md` / `ORG_METADATA.json`), metadata deploy, PermSet assignment, and parent-to-child data import. | • Restored metadata & PermSets in target org<br>• Imported records in parent-to-child order<br>• Ephemeral `/tmp/sf_restore_*` (auto-deleted on exit) | **Safe Check / Auto-Discovery:**<br>`./sf_org_restore.sh --backup ~/SF_Backups/coral-cloud.tar.gz --alias coral-cloud`<br><br>**Dry-Run Validation:**<br>`./sf_org_restore.sh --backup ~/SF_Backups/coral-cloud --alias coral-cloud-new --dry-run`<br><br>**Explicit Replacement Playground:**<br>`./sf_org_restore.sh --backup ~/SF_Backups/coral-cloud.tar.gz --alias coral-cloud --instance-url https://orgfarm-xxxx.develop.my.salesforce.com --username user@orgfarm.salesforce.com` |

### Troubleshooting Guide

| Symptom / Error Message | Root Cause | Resolution |
| :--- | :--- | :--- |
| `FATAL ERROR: Ineffective mark-compacts near heap limit` | Node.js default 4 GB V8 heap limit exceeded while unpacking large metadata payloads. | Already handled automatically inside both scripts (`export NODE_OPTIONS="--max-old-space-size=16384"` with `trap` cleanup). Ensure you are running the latest script versions. |
| `Target org '<alias>' is ACTIVE both locally and remotely — nothing needs to be done!` | `sf_org_restore.sh` detected that the target org is still alive and matches your expected URL/username, so its safety guard short-circuited (`exit 0`). | Expected safe behavior. Pass `--force` only if you deliberately want to overwrite an active org. |
| `Aborted due to username mismatch (logged in as '...', expected '...')` | Browser OAuth automatically reused an active cookie from a different Salesforce playground. | Open an **Incognito/Private** browser window or log out of the other playground in your browser before running `sf_org_restore.sh`. |
| `Cannot connect to org '<alias>'. Run 'sf org login web' first.` | Source org session expired or alias was never authenticated on this machine. | Run `sf org login web --instance-url https://<domain>.my.salesforce.com --alias <alias>` and re-run `sf_org_backup.sh`. |
| Metadata deploy fails on `AiAgentDefinition` or `DigitalExperienceBundle` | Target replacement playground does not have Einstein/Agentforce or Digital Experiences toggled ON yet. | Enable **Einstein**, **Agentforce**, and **Digital Experiences** in Setup (see [Section 5](#5-caveats-limitations--post-restore-manual-ui-steps)), then re-run `sf_org_restore.sh`. |
| `Import reported warnings/errors for <ChildObject__c>` | Child table references old Salesforce `Id`s from the expired org or triggers a duplicate rule. | Temporarily deactivate strict duplicate rules in the target org or update parent lookup IDs in `data/json/<ChildObject__c>.json` using the newly created parent IDs from `data/json/<ParentObject>.json`. |

[⬆️ Back to Table of Contents](#table-of-contents)

---

## 7. Example Run


### sf_org_backup.sh

```bash
shaikatm-ltmj96l:SF_Backups shaikat.majumdar$ ./sf_org_backup.sh my-playground
```

**OUTPUT:**

```

[INFO]  0. Running pre-flight checks for 'my-playground'...
  -> Authenticated: shaikat.majumdar@cunning-fox-wrr03f.com (00Dak00001XptzpEAB) @ https://cunning-fox-wrr03f-dev-ed.trailblaze.my.salesforce.com

[INFO]  1. [INCREMENTAL] Existing backup folder found at: ./backups/my-playground
  -> Loaded prior watermarks: lastBackupTimestamp=2026-12-11T21:27:22.000+0000, lastSourceRevision=0

[INFO]  2. Syncing metadata...
  -> No prior SourceMember watermark found — running in-place source-tracked sync...

 ────────────── Retrieving Metadata ──────────────

 Retrieving v68.0 metadata from shaikat.majumdar@cunning-fox-wrr03f.com using the v68.0 SOAP API

 ✔Preparing retrieve request 2ms
 ✔Sending request to org 466ms
 ✔Waiting for the org to respond 2ms
 ✔Retrieving Metadata 36.14s
 ✔Done 0ms

 Status: Succeeded
 Elapsed Time: 36.44s


Retrieved Source
┌─────────┬───────────────────────────────────────────────────────────────────────────────────┬────────────────────┬───────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────┐
│ State   │ Name                                                                              │ Type               │ Path                                                                                                                          │
├─────────┼───────────────────────────────────────────────────────────────────────────────────┼────────────────────┼───────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────┤
│ Changed │ standard__AllTabSet                                                               │ CustomApplication  │ force-app/main/default/applications/standard__AllTabSet.app-meta.xml                                                          │
│ Changed │ standard__AlmDevops                                                               │ CustomApplication  │ force-app/main/default/applications/standard__AlmDevops.app-meta.xml                                                          │
│ Changed │ standard__AppLauncher                                                             │ CustomApplication  │ force-app/main/default/applications/standard__AppLauncher.app-meta.xml                                                        │
│ Changed │ standard__Approvals                                                               │ CustomApplication  │ force-app/main/default/applications/standard__Approvals.app-meta.xml                                                          │
│ Changed │ standard__Chatter                                                                 │ CustomApplication  │ force-app/main/default/applications/standard__Chatter.app-meta.xml                                                            │
│ Changed │ standard__Community                                                               │ CustomApplication  │ force-app/main/default/applications/standard__Community.app-meta.xml                                                          │
.
.
.
│ Changed │ Idea.InternalIdeasIdeaRecordType                                                  │ RecordType         │ force-app/main/default/objects/Idea/recordTypes/InternalIdeasIdeaRecordType.recordType-meta.xml                               │
│ Changed │ ApexDevNet                                                                        │ RemoteSiteSetting  │ force-app/main/default/remoteSiteSettings/ApexDevNet.remoteSite-meta.xml                                                      │
│ Changed │ User.NoUsernameChangesAllowed                                                     │ ValidationRule     │ force-app/main/default/objects/User/validationRules/NoUsernameChangesAllowed.validationRule-meta.xml                          │
│ Changed │ Account.Billing                                                                   │ WebLink            │ force-app/main/default/objects/Account/webLinks/Billing.webLink-meta.xml                                                      │
│ Changed │ Campaign.ViewCampaignInfluenceReport                                              │ WebLink            │ force-app/main/default/objects/Campaign/webLinks/ViewCampaignInfluenceReport.webLink-meta.xml                                 │
│ Changed │ Case.UpsellCrosssellOpportunity                                                   │ WebLink            │ force-app/main/default/objects/Case/webLinks/UpsellCrosssellOpportunity.webLink-meta.xml                                      │
│ Changed │ Opportunity.DeliveryStatus                                                        │ WebLink            │ force-app/main/default/objects/Opportunity/webLinks/DeliveryStatus.webLink-meta.xml                                           │
└─────────┴───────────────────────────────────────────────────────────────────────────────────┴────────────────────┴───────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────┘


[INFO]  3. Syncing database records (JSON + CSV)...
  -> Account: 0 changes (skipped)
  -> Contact: 0 changes (skipped)
  -> Lead: 0 changes (skipped)
  -> Opportunity: 0 changes (skipped)
  -> Case: 0 changes (skipped)
  -> Task: exporting full table...
  -> Event: exporting full table...
  -> MessagingSession: exporting full table...
  [WARN] Skipped No: unable to resolve queryable fields.
  [WARN] Skipped CUSTOM: unable to resolve queryable fields.
  [WARN] Skipped objects: unable to resolve queryable fields.
  [WARN] Skipped found.: unable to resolve queryable fields.

[INFO]  4. Writing ORG_METADATA.json with updated watermarks...

[INFO]  5. Updating restore checklist: ./backups/my-playground/RESTORE_CHECKLIST.md

[INFO]  6. Recreating compressed archive: ./backups/my-playground.tar.gz

[INFO]  Backup Complete!
  -> Mode      : INCREMENTAL
  -> Folder    : ./backups/my-playground
  -> Archive   : ./backups/my-playground.tar.gz
  -> Metadata  : ./backups/my-playground/ORG_METADATA.json
  -> Checklist : ./backups/my-playground/RESTORE_CHECKLIST.md
```

### sf_org_restore.sh

```bash
shaikatm-ltmj96l:SF_Backups shaikat.majumdar$ ./sf_org_restore.sh \
> --backup ./backups/my-playground.tar.gz \
> --alias my-playground \
> --instance-url https://cunning-fox-wrr03f-dev-ed.trailblaze.my.salesforce.com \
> --username shaikat.majumdar@cunning-fox-wrr03f.com
```

**OUTPUT:**

```
[INFO]  0. Extracting archive './backups/my-playground.tar.gz' into temporary workspace...

[INFO]  1. Discovering & validating target connection parameters...
  -> Target Alias : my-playground
  -> Instance URL : https://cunning-fox-wrr03f-dev-ed.trailblaze.my.salesforce.com  [source: CLI flag]
  -> Username     : shaikat.majumdar@cunning-fox-wrr03f.com  [source: CLI flag]

[INFO]  2. Checking local CLI state AND live remote reachability for 'my-playground'...
  -> Local session found (shaikat.majumdar@cunning-fox-wrr03f.com @ https://cunning-fox-wrr03f-dev-ed.trailblaze.my.salesforce.com). Pinging remote org...

[INFO]  Target org 'my-playground' is ACTIVE both locally and remotely and matches your URL/username — nothing needs to be done!
  -> Org Id       : 00Dak00001XptzpEAB
  -> Username     : shaikat.majumdar@cunning-fox-wrr03f.com
  -> Instance URL : https://cunning-fox-wrr03f-dev-ed.trailblaze.my.salesforce.com
  -> Action       : Short-circuiting safely (exit 0). Zero changes made.
```

[⬆️ Back to Table of Contents](#table-of-contents)

---
