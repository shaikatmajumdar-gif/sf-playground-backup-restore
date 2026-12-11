#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Salesforce Org All-Inclusive Incremental Backup Script
# - Production-hardened, idempotent, and cleanly formatted for maintainability
# - Captures & restores original NODE_OPTIONS via EXIT / INT / TERM trap
# - Uses deterministic <output-base-dir>/<org-alias> path (no timestamps)
# - Default mode: TRUE INCREMENTAL
#     * Preserves existing backup folder & force-app/
#     * Queries Tooling API SourceMember (RevisionCounter > lastSourceRevision)
#       to retrieve ONLY modified/added metadata components
#     * Queries records modified since lastBackupTimestamp (SystemModstamp) +
#       IsDeleted = true ALL ROWS to merge deltas into existing JSON & CSV files
#     * Creates/updates ORG_METADATA.json even on top of an older backup folder
# - --full flag: Cleanly wipes existing backup folder & rebuilds from scratch
# - Always deletes & recreates <org-alias>.tar.gz cleanly at the end
# ==============================================================================

# --- 1. Capture & Restore Environment State (Idempotent Cleanup) ---
HAD_NODE_OPTIONS=false
ORIG_NODE_OPTIONS=""

if [[ -n "${NODE_OPTIONS+x}" ]]; then
  HAD_NODE_OPTIONS=true
  ORIG_NODE_OPTIONS="${NODE_OPTIONS}"
fi

TEMP_DIR=""

cleanup() {
  if [[ -n "${TEMP_DIR}" && -d "${TEMP_DIR}" ]]; then
    rm -rf "${TEMP_DIR}" || true
  fi

  if [[ "${HAD_NODE_OPTIONS}" == true ]]; then
    export NODE_OPTIONS="${ORIG_NODE_OPTIONS}"
  else
    unset NODE_OPTIONS || true
  fi
}
trap cleanup EXIT INT TERM

# Raise Node.js V8 heap limit to 16GB strictly for the lifetime of this script
export NODE_OPTIONS="--max-old-space-size=16384"

# --- 2. Logging Helpers ---
log_info()  { printf "\n[INFO]  %s\n" "$1"; }
log_step()  { printf "  -> %s\n" "$1"; }
log_warn()  { printf "  [WARN] %s\n" "$1" >&2; }
log_error() { printf "\n[ERROR] %s\n" "$1" >&2; exit 1; }

# --- 3. Argument Parsing & Input Validation ---
usage() {
  cat <<EOF >&2
Usage: $0 <org-alias-or-username> [output-base-dir] [--full]

Modes:
  (Default)  Incremental sync: preserves existing backup directory, creates or
             updates ORG_METADATA.json, fetches only changed metadata & data
             deltas, and rebuilds <org-alias>.tar.gz.
  --full     Clean full reset: wipes existing <output-base-dir>/<org-alias>
             folder and downloads all metadata & records from scratch.

Examples:
  $0 coral-cloud ~/SF_Backups
  $0 coral-cloud ~/SF_Backups --full
EOF
  exit 1
}

ORG_ALIAS=""
BASE_DIR="./backups"
FULL_BACKUP=false

POSITIONAL=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --full)
      FULL_BACKUP=true
      shift
      ;;
    -h|--help)
      usage
      ;;
    --*)
      log_error "Unknown flag: $1"
      ;;
    *)
      POSITIONAL+=("$1")
      shift
      ;;
  esac
done

if [[ ${#POSITIONAL[@]} -lt 1 || ${#POSITIONAL[@]} -gt 2 ]]; then
  usage
fi

ORG_ALIAS="${POSITIONAL[0]}"
if [[ ${#POSITIONAL[@]} -eq 2 ]]; then
  BASE_DIR="${POSITIONAL[1]}"
fi

SAFE_ORG_NAME=$(printf "%s" "${ORG_ALIAS}" | tr -cs '[:alnum:]_-' '_')
if [[ -z "${SAFE_ORG_NAME}" || "${SAFE_ORG_NAME}" == "_" ]]; then
  log_error "Invalid org alias provided."
fi

BACKUP_DIR="${BASE_DIR}/${SAFE_ORG_NAME}"
ARCHIVE_PATH="${BASE_DIR}/${SAFE_ORG_NAME}.tar.gz"
CHECKLIST_PATH="${BACKUP_DIR}/RESTORE_CHECKLIST.md"
META_JSON_PATH="${BACKUP_DIR}/ORG_METADATA.json"

# --- 4. Pre-Flight Dependency & Auth Checks ---
log_info "0. Running pre-flight checks for '${ORG_ALIAS}'..."

if ! command -v sf >/dev/null 2>&1; then
  log_error "Salesforce CLI ('sf') is not installed or not in PATH."
fi

if ! command -v python3 >/dev/null 2>&1; then
  log_error "'python3' is required for delta merging & field resolution."
fi

TEMP_DIR=$(mktemp -d "/tmp/sf_backup_XXXXXX")
ORG_DISPLAY_FILE="${TEMP_DIR}/org_display.json"

if ! sf org display   --target-org "${ORG_ALIAS}"   --json > "${ORG_DISPLAY_FILE}" 2>/dev/null; then
  log_error "Cannot connect to org '${ORG_ALIAS}'. Run 'sf org login web --alias ${ORG_ALIAS}' first."
fi

# Validate and extract core org metadata fields into clean variables
if ! ORG_PARSED=$(
  python3 - "${ORG_DISPLAY_FILE}" <<'PY'
import sys
import json

with open(sys.argv[1], "r", encoding="utf-8") as f:
    text = f.read()

start = text.find("{")
if start == -1:
    sys.exit(1)

data = json.loads(text[start:])
res = data.get("result", {})

org_id = (res.get("id") or "").strip()
username = (res.get("username") or "").strip()
instance_url = (res.get("instanceUrl") or "").strip().rstrip("/")
api_ver = (res.get("apiVersion") or "68.0").strip()

if not org_id or not username:
    sys.exit(1)

print(f"{org_id}|{username}|{instance_url}|{api_ver}")
PY
); then
  log_error "Invalid JSON returned by 'sf org display' for '${ORG_ALIAS}'."
fi

IFS='|' read -r SRC_ORG_ID SRC_USERNAME SRC_INSTANCE_URL SRC_API_VERSION <<< "${ORG_PARSED}"
log_step "Authenticated: ${SRC_USERNAME} (${SRC_ORG_ID}) @ ${SRC_INSTANCE_URL}"

# --- 5. Determine Mode (Full vs. Incremental) & Initialize Workspace ---
mkdir -p "${BASE_DIR}"

if [[ "${FULL_BACKUP}" == true ]]; then
  log_info "1. [--full] Performing clean full reset of: ${BACKUP_DIR}"
  if [[ -e "${BACKUP_DIR}" ]]; then
    rm -rf "${BACKUP_DIR}"
  fi
elif [[ -d "${BACKUP_DIR}/force-app" ]]; then
  log_info "1. [INCREMENTAL] Existing backup folder found at: ${BACKUP_DIR}"
else
  log_info "1. No prior backup folder found — initializing clean baseline at: ${BACKUP_DIR}"
  FULL_BACKUP=true
fi

mkdir -p "${BACKUP_DIR}/data/json"
mkdir -p "${BACKUP_DIR}/data/csv"
mkdir -p "${BACKUP_DIR}/force-app"

# Scaffold sfdx-project.json if missing
if [[ ! -f "${BACKUP_DIR}/sfdx-project.json" ]]; then
  if [[ -f "sfdx-project.json" ]]; then
    cp "sfdx-project.json" "${BACKUP_DIR}/sfdx-project.json"
  else
    cat <<'EOF' > "${BACKUP_DIR}/sfdx-project.json"
{
  "packageDirectories": [
    {
      "path": "force-app",
      "default": true
    }
  ],
  "namespace": "",
  "sfdcLoginUrl": "https://login.salesforce.com",
  "sourceApiVersion": "68.0"
}
EOF
  fi
fi

# Read previous watermarks from ORG_METADATA.json if available
PREV_TIMESTAMP=""
PREV_REVISION=0
HAS_PRIOR_WATERMARK=false

if [[ "${FULL_BACKUP}" == false && -f "${META_JSON_PATH}" ]]; then
  WATERMARKS=$(
    python3 - "${META_JSON_PATH}" <<'PY'
import sys
import json

try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        m = json.load(f)
    ts = (m.get("lastBackupTimestamp") or "").strip()
    rev = int(m.get("lastSourceRevision") or 0)
    print(f"{ts}|{rev}")
except Exception:
    print("|0")
PY
  )
  IFS='|' read -r PREV_TIMESTAMP PREV_REVISION <<< "${WATERMARKS}"

  if [[ -n "${PREV_TIMESTAMP}" ]]; then
    HAS_PRIOR_WATERMARK=true
    log_step "Loaded prior watermarks: lastBackupTimestamp=${PREV_TIMESTAMP}, lastSourceRevision=${PREV_REVISION}"
  fi
elif [[ "${FULL_BACKUP}" == false ]]; then
  log_step "ORG_METADATA.json not present yet (upgrading legacy folder) — will generate and sync deltas."
fi

# Capture current UTC timestamp BEFORE querying so no changes during the run are missed next time
RUN_START_UTC=$(
  python3 -c '
from datetime import datetime, timezone
print(datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000+0000"))
'
)

# Query current max SourceMember RevisionCounter from Tooling API (if org supports source tracking)
MAX_REV_FILE="${TEMP_DIR}/max_rev.json"
MAX_REV_SOQL="SELECT MAX(RevisionCounter) maxRev FROM SourceMember"

sf data query   --use-tooling-api   --query "${MAX_REV_SOQL}"   --target-org "${ORG_ALIAS}"   --json > "${MAX_REV_FILE}" 2>/dev/null || echo "{}" > "${MAX_REV_FILE}"

CURRENT_MAX_REV=$(
  python3 - "${MAX_REV_FILE}" <<'PY'
import sys
import json

try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        text = f.read()
    start = text.find("{")
    data = json.loads(text[start:]) if start != -1 else {}
    recs = data.get("result", {}).get("records", [])
    val = recs[0].get("maxRev") if recs else 0
    print(int(val or 0))
except Exception:
    print(0)
PY
)

# --- 6. Metadata Sync (Incremental Delta vs. Full Retrieve) ---
run_full_metadata_retrieve() {
  log_step "Discovering all standard objects in '${ORG_ALIAS}'..."

  local STANDARD_OBJ_FLAGS=()
  while IFS= read -r OBJ; do
    if [[ -n "${OBJ}" ]]; then
      STANDARD_OBJ_FLAGS+=(-m "CustomObject:${OBJ}")
    fi
  done < <(
    sf sobject list       --sobject standard       --target-org "${ORG_ALIAS}" 2>/dev/null || true
  )

  # Maintainable array of metadata types for full retrieval
  local METADATA_TYPES=(
    AiAgentDefinition
    AiAgentDefinitionVersion
    AiAuthoringBundle
    GenAiPlannerBundle
    GenAiPlugin
    GenAiFunction
    GenAiPromptTemplate
    ApexClass
    ApexTrigger
    LightningComponentBundle
    AuraDefinitionBundle
    Flow
    CustomObject
    GlobalValueSet
    CustomMetadata
    CustomLabels
    FlexiPage
    Layout
    QuickAction
    StaticResource
    ContentAsset
    PermissionSet
    PermissionSetGroup
    CustomTab
    CustomApplication
    RemoteSiteSetting
    NamedCredential
    ExternalCredential
    DigitalExperienceBundle
    DigitalExperienceConfig
    Network
    CustomSite
  )

  local META_FLAGS=()
  for MTYPE in "${METADATA_TYPES[@]}"; do
    META_FLAGS+=(-m "${MTYPE}")
  done

  log_step "Retrieving full metadata set (${#STANDARD_OBJ_FLAGS[@]} standard objects + ${#METADATA_TYPES[@]} metadata types)..."

  (
    cd "${BACKUP_DIR}"
    sf project retrieve start       "${META_FLAGS[@]}"       "${STANDARD_OBJ_FLAGS[@]}"       --target-org "${ORG_ALIAS}"       --ignore-conflicts
  )
}

log_info "2. Syncing metadata..."

if [[ "${FULL_BACKUP}" == true ]]; then
  run_full_metadata_retrieve

elif [[ "${HAS_PRIOR_WATERMARK}" == true && "${PREV_REVISION}" -gt 0 && "${CURRENT_MAX_REV}" -gt 0 ]]; then
  if [[ "${CURRENT_MAX_REV}" -le "${PREV_REVISION}" ]]; then
    log_step "Zero metadata revisions since last backup (RevisionCounter=${CURRENT_MAX_REV}). Skipping metadata retrieve!"
  else
    log_step "Querying SourceMember deltas (RevisionCounter > ${PREV_REVISION} up to ${CURRENT_MAX_REV})..."

    DELTA_JSON_FILE="${TEMP_DIR}/source_deltas.json"
    DELTA_SOQL="SELECT MemberType, MemberName, IsNameObsolete FROM SourceMember WHERE RevisionCounter > ${PREV_REVISION}"

    sf data query       --use-tooling-api       --query "${DELTA_SOQL}"       --target-org "${ORG_ALIAS}"       --json > "${DELTA_JSON_FILE}" 2>/dev/null || echo "{}" > "${DELTA_JSON_FILE}"

    DELTA_ITEMS=$(
      python3 - "${DELTA_JSON_FILE}" <<'PY'
import sys
import json

SUB_OBJECT_TYPES = {
    "CustomField",
    "ValidationRule",
    "ListView",
    "RecordType",
    "CompactLayout",
    "WebLink",
}

try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        text = f.read()
    start = text.find("{")
    data = json.loads(text[start:]) if start != -1 else {}
    recs = data.get("result", {}).get("records", [])

    seen = set()
    for r in recs:
        mtype = r.get("MemberType", "")
        mname = r.get("MemberName", "")
        obsolete = bool(r.get("IsNameObsolete", False))

        if mtype and mname and not obsolete:
            if mtype in SUB_OBJECT_TYPES:
                parent_obj = mname.split(".")[0]
                key = f"CustomObject:{parent_obj}"
            else:
                key = f"{mtype}:{mname}"

            if key not in seen:
                seen.add(key)
                print(key)
except Exception:
    pass
PY
    )

    if [[ -z "${DELTA_ITEMS}" ]]; then
      log_step "No non-obsolete metadata changes to retrieve."
    else
      DELTA_FLAGS=()
      while IFS= read -r ITEM; do
        if [[ -n "${ITEM}" ]]; then
          DELTA_FLAGS+=(-m "${ITEM}")
        fi
      done <<< "${DELTA_ITEMS}"

      log_step "Retrieving ${#DELTA_FLAGS[@]} changed metadata item(s)..."
      (
        cd "${BACKUP_DIR}"
        sf project retrieve start           "${DELTA_FLAGS[@]}"           --target-org "${ORG_ALIAS}"           --ignore-conflicts
      )
    fi
  fi

else
  log_step "No prior SourceMember watermark found — running in-place source-tracked sync..."
  (
    cd "${BACKUP_DIR}"
    sf project retrieve start       --source-dir force-app       --target-org "${ORG_ALIAS}"       --ignore-conflicts
  )
fi

# --- 7. Incremental Data Sync (SystemModstamp + IsDeleted Merge) ---
log_info "3. Syncing database records (JSON + CSV)..."

export_or_merge_object_data() {
  local OBJ="$1"
  local DESC_FILE="${TEMP_DIR}/desc_${OBJ}.json"

  sf sobject describe     --sobject "${OBJ}"     --target-org "${ORG_ALIAS}"     --json > "${DESC_FILE}" 2>/dev/null || true

  local FIELDS
  FIELDS=$(
    python3 - "${DESC_FILE}" <<'PY'
import sys
import json

EXCLUDED_TYPES = {"address", "location", "base64"}

try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        text = f.read()
    start = text.find("{")
    data = json.loads(text[start:]) if start != -1 else {}
    fields = [
        fld["name"]
        for fld in data.get("result", {}).get("fields", [])
        if fld.get("type") not in EXCLUDED_TYPES
    ]
    print(",".join(fields))
except Exception:
    print("")
PY
  )

  if [[ -z "${FIELDS}" ]]; then
    log_warn "Skipped ${OBJ}: unable to resolve queryable fields."
    return
  fi

  local JSON_FILE="${BACKUP_DIR}/data/json/${OBJ}.json"
  local CSV_FILE="${BACKUP_DIR}/data/csv/${OBJ}.csv"
  local HAS_SYSMOD=false

  if [[ ",${FIELDS}," == *",SystemModstamp,"* ]]; then
    HAS_SYSMOD=true
  fi

  if [[ "${FULL_BACKUP}" == false && "${HAS_PRIOR_WATERMARK}" == true && -f "${JSON_FILE}" && "${HAS_SYSMOD}" == true ]]; then
    local DELTA_REC_FILE="${TEMP_DIR}/delta_${OBJ}.json"
    local DELETED_REC_FILE="${TEMP_DIR}/del_${OBJ}.json"

    local DELTA_DATA_SOQL="SELECT ${FIELDS} FROM ${OBJ} WHERE SystemModstamp > ${PREV_TIMESTAMP}"
    local DELETED_DATA_SOQL="SELECT Id FROM ${OBJ} WHERE IsDeleted = true AND SystemModstamp > ${PREV_TIMESTAMP} ALL ROWS"

    sf data query       --query "${DELTA_DATA_SOQL}"       --target-org "${ORG_ALIAS}"       --json > "${DELTA_REC_FILE}" 2>/dev/null || echo "{}" > "${DELTA_REC_FILE}"

    sf data query       --query "${DELETED_DATA_SOQL}"       --target-org "${ORG_ALIAS}"       --json > "${DELETED_REC_FILE}" 2>/dev/null || echo "{}" > "${DELETED_REC_FILE}"

    MERGE_STATUS=$(
      python3 -         "${OBJ}"         "${FIELDS}"         "${JSON_FILE}"         "${CSV_FILE}"         "${DELTA_REC_FILE}"         "${DELETED_REC_FILE}" <<'PY'
import sys
import json
import csv

obj_name, fields_str, json_path, csv_path, delta_file, del_file = sys.argv[1:7]
field_list = [f for f in fields_str.split(",") if f]

def load_sf_json(path):
    try:
        with open(path, "r", encoding="utf-8") as f:
            text = f.read()
        start = text.find("{")
        return json.loads(text[start:]) if start != -1 else {}
    except Exception:
        return {}

delta_recs = load_sf_json(delta_file).get("result", {}).get("records", [])
del_recs = load_sf_json(del_file).get("result", {}).get("records", [])

if not delta_recs and not del_recs:
    print("UNCHANGED|0|0")
    sys.exit(0)

with open(json_path, "r", encoding="utf-8") as f:
    existing_payload = json.load(f)

existing_recs = existing_payload.get("records", [])
by_id = {}
order = []

for r in existing_recs:
    rid = r.get("Id")
    if rid:
        by_id[rid] = r
        order.append(rid)

deleted_ids = {r.get("Id") for r in del_recs if r.get("Id")}
for did in deleted_ids:
    by_id.pop(did, None)

for r in delta_recs:
    rid = r.get("Id")
    if not rid:
        continue

    clean_rec = {k: v for k, v in r.items() if k != "attributes"}
    if rid in by_id:
        ref_id = by_id[rid].get("attributes", {}).get("referenceId", f"{obj_name}Ref{rid}")
    else:
        ref_id = f"{obj_name}Ref{rid}"
        order.append(rid)

    clean_rec["attributes"] = {"type": obj_name, "referenceId": ref_id}
    by_id[rid] = clean_rec

merged_recs = [by_id[rid] for rid in order if rid in by_id]

with open(json_path, "w", encoding="utf-8") as f:
    json.dump({"records": merged_recs}, f, indent=2)

with open(csv_path, "w", encoding="utf-8", newline="") as f:
    writer = csv.DictWriter(f, fieldnames=field_list, extrasaction="ignore")
    writer.writeheader()
    for r in merged_recs:
        writer.writerow({k: ("" if r.get(k) is None else r.get(k)) for k in field_list})

print(f"MERGED|{len(delta_recs)}|{len(deleted_ids)}")
PY
    )

    IFS='|' read -r M_STATE M_UPSERTED M_DELETED <<< "${MERGE_STATUS}"
    if [[ "${M_STATE}" == "UNCHANGED" ]]; then
      log_step "${OBJ}: 0 changes (skipped)"
    else
      log_step "${OBJ}: merged ${M_UPSERTED} upserted, ${M_DELETED} deleted row(s)"
    fi
  else
    log_step "${OBJ}: exporting full table..."

    sf data export tree       --query "SELECT ${FIELDS} FROM ${OBJ}"       --output-dir "${BACKUP_DIR}/data/json"       --target-org "${ORG_ALIAS}" >/dev/null 2>&1       || log_warn "Skipped JSON export for ${OBJ}."

    sf data query       --query "SELECT ${FIELDS} FROM ${OBJ}"       --result-format csv       --target-org "${ORG_ALIAS}" > "${CSV_FILE}" 2>/dev/null       || log_warn "Skipped CSV export for ${OBJ}."
  fi
}

CORE_STANDARD_OBJECTS=(
  Account
  Contact
  Lead
  Opportunity
  Case
  Task
  Event
  MessagingSession
)

for OBJ in "${CORE_STANDARD_OBJECTS[@]}"; do
  export_or_merge_object_data "${OBJ}"
done

CUSTOM_OBJECTS=$(
  sf sobject list     --sobject custom     --target-org "${ORG_ALIAS}" 2>/dev/null || true
)

if [[ -n "${CUSTOM_OBJECTS}" ]]; then
  for OBJ in ${CUSTOM_OBJECTS}; do
    export_or_merge_object_data "${OBJ}"
  done
else
  log_step "No custom objects found in '${ORG_ALIAS}'."
fi

# --- 8. Write / Update ORG_METADATA.json (Pure Argument-Based, Zero Stdin Reading) ---
log_info "4. Writing ORG_METADATA.json with updated watermarks..."

python3 -   "${META_JSON_PATH}"   "${ORG_ALIAS}"   "${SRC_ORG_ID}"   "${SRC_USERNAME}"   "${SRC_INSTANCE_URL}"   "${SRC_API_VERSION}"   "${RUN_START_UTC}"   "${CURRENT_MAX_REV}" <<'PY'
import sys
import json

(
    out_path,
    alias,
    org_id,
    username,
    instance_url,
    api_ver,
    run_ts,
    max_rev,
) = sys.argv[1:9]

meta = {
    "alias": alias,
    "orgId": org_id,
    "username": username,
    "instanceUrl": instance_url,
    "apiVersion": api_ver,
    "lastBackupTimestamp": run_ts,
    "lastSourceRevision": int(max_rev or 0),
}

with open(out_path, "w", encoding="utf-8") as f:
    json.dump(meta, f, indent=2)
PY

# --- 9. Refresh RESTORE_CHECKLIST.md ---
log_info "5. Updating restore checklist: ${CHECKLIST_PATH}"

INSTALLED_PACKAGES=$(
  sf package installed list     --target-org "${ORG_ALIAS}" 2>/dev/null || echo "None or unable to list"
)

cat <<EOF > "${CHECKLIST_PATH}"
# Restore Audit Checklist for \`${ORG_ALIAS}\`
- **Last Backup Run (UTC):** ${RUN_START_UTC}
- **Last Source Revision:** ${CURRENT_MAX_REV}
- **Source Org Alias:** \`${ORG_ALIAS}\`
- **Source Username:** \`${SRC_USERNAME}\`
- **Source Instance URL:** \`${SRC_INSTANCE_URL}\`

## 1. Manual Setup Toggles Required in Target Org Before Deploying
- [ ] Enable **Einstein Generative AI** & **Agentforce** in Setup
- [ ] Enable **Digital Experiences** and register a My Domain
- [ ] Re-enter secrets in **Named Credentials** / **External Credentials** (stripped by Salesforce on export)

## 2. Installed Packages in Source Org
*(Install these AppExchange / Trailhead packages in the target org before running \`sf project deploy start\`)*
\`\`\`text
${INSTALLED_PACKAGES}
\`\`\`

## 3. Backed-Up Table Row Counts

| Object API Name | Local Rows |
| :--- | :--- |
EOF

for CSV_F in "${BACKUP_DIR}/data/csv"/*.csv; do
  if [[ ! -e "${CSV_F}" ]]; then
    continue
  fi

  OBJ_NAME=$(basename "${CSV_F}" ".csv")
  ROW_CNT=$(
    python3 - "${CSV_F}" <<'PY' 2>/dev/null || echo "0"
import sys
import csv

with open(sys.argv[1], "r", encoding="utf-8") as f:
    rows = list(csv.reader(f))

print(max(0, len(rows) - 1))
PY
  )
  printf "| \`%s\` | %s |
" "${OBJ_NAME}" "${ROW_CNT}" >> "${CHECKLIST_PATH}"
done

# --- 10. Blow Away Old Archive & Recreate Fresh Compressed Archive ---
log_info "6. Recreating compressed archive: ${ARCHIVE_PATH}"

if [[ -e "${ARCHIVE_PATH}" ]]; then
  rm -f "${ARCHIVE_PATH}"
fi

tar -czf "${ARCHIVE_PATH}" -C "${BASE_DIR}" "${SAFE_ORG_NAME}"

MODE_LABEL="INCREMENTAL"
if [[ "${FULL_BACKUP}" == true ]]; then
  MODE_LABEL="FULL"
fi

log_info "Backup Complete!"
log_step "Mode      : ${MODE_LABEL}"
log_step "Folder    : ${BACKUP_DIR}"
log_step "Archive   : ${ARCHIVE_PATH}"
log_step "Metadata  : ${META_JSON_PATH}"
log_step "Checklist : ${CHECKLIST_PATH}"
