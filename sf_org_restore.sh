#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Salesforce Org Companion Restore Script
# - Production-hardened, idempotent, and cleanly formatted for maintainability
# - Auto-discovers --instance-url and --username from:
#     1) Explicit CLI flags (--instance-url / --username) [Highest Priority]
#     2) Backup's ORG_METADATA.json (saved by sf_org_backup.sh)
#     3) ~/.cheatsheets/Playground.md (matched by alias or username)
# - Enforces strict HTTPS URL & email-format username validation before login
# - Checks BOTH local CLI state and live remote org availability:
#     * Both active & matching -> Short-circuits safely (exit 0)
#     * Stale local / dead remote / mismatch -> Purges stale local auth/alias & restores
# - Works directly with folders or .tar.gz archives created by sf_org_backup.sh
# ==============================================================================

# --- 1. Capture & Restore Environment State (Idempotent Cleanup) ---
HAD_NODE_OPTIONS=false
ORIG_NODE_OPTIONS=""

if [[ -n "${NODE_OPTIONS+x}" ]]; then
  HAD_NODE_OPTIONS=true
  ORIG_NODE_OPTIONS="${NODE_OPTIONS}"
fi

TEMP_EXTRACT_DIR=""

cleanup() {
  if [[ -n "${TEMP_EXTRACT_DIR}" && -d "${TEMP_EXTRACT_DIR}" ]]; then
    rm -rf "${TEMP_EXTRACT_DIR}" || true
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

# --- 3. Argument Parsing & Help ---
usage() {
  cat <<EOF >&2
Usage:
  $0 --backup <path> --alias <alias> [--instance-url <url>] [--username <email>] [--cheatsheet <file>] [--dry-run] [--skip-data] [--force]
  (Also supports positional: $0 <backup-path> <target-org-alias> [flags...])

Required Arguments:
  --backup <path>          Backup folder or .tar.gz archive created by sf_org_backup.sh
  --alias <alias>          Target Salesforce CLI alias (e.g., coral-cloud)

Optional Connection Overrides (Auto-discovered if omitted):
  --instance-url <url>     My Domain URL (e.g., https://orgfarm-045eb87a72-dev-ed.develop.my.salesforce.com)
  --username <email>       Expected Salesforce username (e.g., epic.th.07efef44c470@orgfarm.salesforce.com)
  --cheatsheet <file>      Path to cheatsheet file (default: ~/.cheatsheets/Playground.md)

Execution Flags:
  --dry-run                Validate deployment & preview data import order without mutating org
  --skip-data              Deploy metadata & permission sets only; skip JSON record import
  --force                  Proceed even if target org is already active locally and remotely

Examples:
  # Auto-discover URL & username from backup metadata / ~/.cheatsheets/Playground.md
  $0 --backup ~/SF_Backups/coral-cloud.tar.gz --alias coral-cloud

  # Explicitly supply new replacement playground URL & username
  $0 \
    --backup ~/SF_Backups/coral-cloud.tar.gz \
    --alias coral-cloud \
    --instance-url https://orgfarm-045eb87a72-dev-ed.develop.my.salesforce.com \
    --username epic.th.07efef44c470@orgfarm.salesforce.com
EOF
  exit 1
}

BACKUP_SOURCE=""
TARGET_ORG=""
CLI_INSTANCE_URL=""
CLI_USERNAME=""
CHEATSHEET_PATH="${HOME}/.cheatsheets/Playground.md"
DRY_RUN=false
SKIP_DATA=false
FORCE_RESTORE=false

if [[ $# -ge 2 && "$1" != --* && "$2" != --* ]]; then
  BACKUP_SOURCE="$1"
  TARGET_ORG="$2"
  shift 2
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --backup)
      if [[ $# -lt 2 ]]; then
        log_error "--backup requires a path argument."
      fi
      BACKUP_SOURCE="$2"
      shift 2
      ;;
    --alias|--target-org)
      if [[ $# -lt 2 ]]; then
        log_error "$1 requires an alias argument."
      fi
      TARGET_ORG="$2"
      shift 2
      ;;
    --instance-url)
      if [[ $# -lt 2 ]]; then
        log_error "--instance-url requires a URL argument."
      fi
      CLI_INSTANCE_URL="$2"
      shift 2
      ;;
    --username)
      if [[ $# -lt 2 ]]; then
        log_error "--username requires a username argument."
      fi
      CLI_USERNAME="$2"
      shift 2
      ;;
    --cheatsheet)
      if [[ $# -lt 2 ]]; then
        log_error "--cheatsheet requires a file path argument."
      fi
      CHEATSHEET_PATH="$2"
      shift 2
      ;;
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    --skip-data)
      SKIP_DATA=true
      shift
      ;;
    --force)
      FORCE_RESTORE=true
      shift
      ;;
    -h|--help)
      usage
      ;;
    *)
      log_error "Unknown argument: $1 (Run with --help for usage)"
      ;;
  esac
done

# --- 4. Strict Required Arguments & Format Validation ---
if [[ -z "${BACKUP_SOURCE}" ]]; then
  log_warn "Missing required --backup argument."
  usage
fi

if [[ -z "${TARGET_ORG}" ]]; then
  log_warn "Missing required --alias argument."
  usage
fi

if [[ ! -e "${BACKUP_SOURCE}" ]]; then
  log_error "Backup path does not exist: ${BACKUP_SOURCE}"
fi

ALIAS_REGEX='^[a-zA-Z0-9._-]+$'
if [[ ! "${TARGET_ORG}" =~ ${ALIAS_REGEX} ]]; then
  log_error "Invalid --alias '${TARGET_ORG}'. Use only alphanumeric characters, dots, underscores, or hyphens."
fi

if ! command -v sf >/dev/null 2>&1; then
  log_error "Salesforce CLI ('sf') is not installed or not in PATH."
fi

if ! command -v python3 >/dev/null 2>&1; then
  log_error "'python3' is required for metadata/dependency resolution but was not found."
fi

# --- 5. Resolve Backup Workspace Early (Needed for ORG_METADATA.json Auto-Discovery) ---
WORK_DIR=""

if [[ -d "${BACKUP_SOURCE}" ]]; then
  WORK_DIR="$(cd "${BACKUP_SOURCE}" && pwd)"
  log_info "0. Resolved uncompressed backup folder: ${WORK_DIR}"

elif [[ -f "${BACKUP_SOURCE}" && "${BACKUP_SOURCE}" == *.tar.gz ]]; then
  TEMP_EXTRACT_DIR=$(mktemp -d "/tmp/sf_restore_XXXXXX")
  log_info "0. Extracting archive '${BACKUP_SOURCE}' into temporary workspace..."
  tar -xzf "${BACKUP_SOURCE}" -C "${TEMP_EXTRACT_DIR}"

  WORK_DIR=$(
    find "${TEMP_EXTRACT_DIR}"       -mindepth 1       -maxdepth 1       -type d | head -n 1
  )

  if [[ -z "${WORK_DIR}" ]]; then
    log_error "Archive did not contain a valid backup directory."
  fi

else
  log_error "Backup source must be a directory or a .tar.gz archive created by sf_org_backup.sh."
fi

if [[ ! -d "${WORK_DIR}/force-app" ]]; then
  log_error "Invalid backup: missing 'force-app' directory inside ${WORK_DIR}."
fi

if [[ ! -f "${WORK_DIR}/sfdx-project.json" ]]; then
  log_error "Invalid backup: missing 'sfdx-project.json' inside ${WORK_DIR}."
fi

# --- 6. Intelligent Auto-Discovery of Instance URL & Username ---
log_info "1. Discovering & validating target connection parameters..."

DISCOVERED_INFO=$(
  python3 -     "${TARGET_ORG}"     "${WORK_DIR}/ORG_METADATA.json"     "${CHEATSHEET_PATH}"     "${CLI_INSTANCE_URL}"     "${CLI_USERNAME}" <<'PY'
import sys
import os
import json
import re

alias, meta_file, cheat_file, cli_url, cli_user = sys.argv[1:6]

meta_url = ""
meta_user = ""

if os.path.isfile(meta_file):
    try:
        with open(meta_file, "r", encoding="utf-8") as f:
            m = json.load(f)
        meta_url = (m.get("instanceUrl") or "").strip().rstrip("/")
        meta_user = (m.get("username") or "").strip()
    except Exception:
        pass

cheat_url = ""
cheat_user = ""

if os.path.isfile(cheat_file):
    try:
        with open(cheat_file, "r", encoding="utf-8") as f:
            content = f.read()

        blocks = re.split(r"(?=^#{1,6}\s)|\n\s*\n", content, flags=re.M)
        matched_block = ""

        target_tokens = [
            alias.lower(),
            alias.lower().replace("-", " "),
            alias.lower().replace("_", " "),
        ]
        if meta_user:
            target_tokens.append(meta_user.lower())
        if cli_user:
            target_tokens.append(cli_user.lower())

        for block in blocks:
            block_lower = block.lower()
            if any(tok and tok in block_lower for tok in target_tokens):
                matched_block = block
                break

        if matched_block:
            user_match = re.search(r"(?i)username\s*:\s*([^\s]+)", matched_block)
            url_match = re.search(r"(?i)url\s*:\s*(https?://[^\s]+)", matched_block)
            if user_match:
                cheat_user = user_match.group(1).strip()
            if url_match:
                cheat_url = url_match.group(1).strip().rstrip("/")
    except Exception:
        pass

final_url = (cli_url or cheat_url or meta_url).strip().rstrip("/")
final_user = (cli_user or cheat_user or meta_user).strip()

if cli_url:
    url_src = "CLI flag"
elif cheat_url:
    url_src = "Playground.md"
elif meta_url:
    url_src = "ORG_METADATA.json"
else:
    url_src = "none"

if cli_user:
    user_src = "CLI flag"
elif cheat_user:
    user_src = "Playground.md"
elif meta_user:
    user_src = "ORG_METADATA.json"
else:
    user_src = "none"

print(f"{final_url}|{url_src}|{final_user}|{user_src}")
PY
)

IFS='|' read -r RESOLVED_URL URL_SOURCE RESOLVED_USER USER_SOURCE <<< "${DISCOVERED_INFO}"

if [[ -z "${RESOLVED_URL}" ]]; then
  log_error "Could not determine --instance-url from CLI args, ${WORK_DIR}/ORG_METADATA.json, or ${CHEATSHEET_PATH}. Pass --instance-url explicitly."
fi

URL_REGEX='^https://[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$'
if [[ ! "${RESOLVED_URL}" =~ ${URL_REGEX} ]]; then
  log_error "Invalid Instance URL '${RESOLVED_URL}' (source: ${URL_SOURCE}). Must start with 'https://' and be a valid domain."
fi

USER_REGEX='^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$'
if [[ -n "${RESOLVED_USER}" && ! "${RESOLVED_USER}" =~ ${USER_REGEX} ]]; then
  log_error "Invalid Username '${RESOLVED_USER}' (source: ${USER_SOURCE}). Must be a valid email-style Salesforce username."
fi

log_step "Target Alias : ${TARGET_ORG}"
log_step "Instance URL : ${RESOLVED_URL}  [source: ${URL_SOURCE}]"

if [[ -n "${RESOLVED_USER}" ]]; then
  log_step "Username     : ${RESOLVED_USER}  [source: ${USER_SOURCE}]"
else
  log_warn "Username not specified or auto-discovered; browser login will accept whichever user you authenticate."
fi

# --- 7. Synchronized Local + Remote Org State Check ---
log_info "2. Checking local CLI state AND live remote reachability for '${TARGET_ORG}'..."

LOCAL_DISPLAY_FILE=$(mktemp "/tmp/sf_local_disp_XXXXXX.json")
ALIAS_LIST_FILE=$(mktemp "/tmp/sf_alias_list_XXXXXX.json")

sf org display   --target-org "${TARGET_ORG}"   --json > "${LOCAL_DISPLAY_FILE}" 2>/dev/null || echo "{}" > "${LOCAL_DISPLAY_FILE}"

LOCAL_STATE=$(
  python3 - "${LOCAL_DISPLAY_FILE}" <<'PY'
import sys
import json

try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        text = f.read()
    start = text.find("{")
    data = json.loads(text[start:]) if start != -1 else {}
    res = data.get("result", {})

    org_id = (res.get("id") or "").strip()
    username = (res.get("username") or "").strip()
    instance = (res.get("instanceUrl") or "").strip().rstrip("/")

    if org_id and username:
        print(f"LOCAL_FOUND|{org_id}|{username}|{instance}")
    else:
        print("LOCAL_MISSING|||")
except Exception:
    print("LOCAL_MISSING|||")
PY
)

rm -f "${LOCAL_DISPLAY_FILE}" || true
IFS='|' read -r LOCAL_STATUS LOCAL_ID LOCAL_USER LOCAL_URL <<< "${LOCAL_STATE}"

sf alias list   --json > "${ALIAS_LIST_FILE}" 2>/dev/null || echo "{}" > "${ALIAS_LIST_FILE}"

ALIAS_EXISTS=false
if python3 - "${ALIAS_LIST_FILE}" "${TARGET_ORG}" <<'PY'
import sys
import json

try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        text = f.read()
    start = text.find("{")
    data = json.loads(text[start:]) if start != -1 else {}
    aliases = [a.get("alias") for a in data.get("result", [])]
    sys.exit(0 if sys.argv[2] in aliases else 1)
except Exception:
    sys.exit(1)
PY
then
  ALIAS_EXISTS=true
fi

rm -f "${ALIAS_LIST_FILE}" || true

REMOTE_ALIVE=false
IDENTITY_MATCH=true
HEARTBEAT_SOQL="SELECT Id FROM Organization LIMIT 1"

if [[ "${LOCAL_STATUS}" == "LOCAL_FOUND" ]]; then
  log_step "Local session found (${LOCAL_USER} @ ${LOCAL_URL}). Pinging remote org..."

  if sf data query     --query "${HEARTBEAT_SOQL}"     --target-org "${TARGET_ORG}" >/dev/null 2>&1; then
    REMOTE_ALIVE=true

    if [[ -n "${RESOLVED_URL}" && "${LOCAL_URL}" != "${RESOLVED_URL}" ]]; then
      log_warn "Local URL (${LOCAL_URL}) differs from requested URL (${RESOLVED_URL})."
      IDENTITY_MATCH=false
    fi

    if [[ -n "${RESOLVED_USER}" && "${LOCAL_USER}" != "${RESOLVED_USER}" ]]; then
      log_warn "Local Username (${LOCAL_USER}) differs from requested Username (${RESOLVED_USER})."
      IDENTITY_MATCH=false
    fi
  fi
fi

if [[ "${LOCAL_STATUS}" == "LOCAL_FOUND" && "${REMOTE_ALIVE}" == true && "${IDENTITY_MATCH}" == true ]]; then
  if [[ "${FORCE_RESTORE}" == false ]]; then
    log_info "Target org '${TARGET_ORG}' is ACTIVE both locally and remotely and matches your URL/username — nothing needs to be done!"
    log_step "Org Id       : ${LOCAL_ID}"
    log_step "Username     : ${LOCAL_USER}"
    log_step "Instance URL : ${LOCAL_URL}"
    log_step "Action       : Short-circuiting safely (exit 0). Zero changes made."
    exit 0
  else
    log_warn "Target org '${TARGET_ORG}' is active (${LOCAL_ID}), proceeding only because --force was passed."
  fi

elif [[ "${LOCAL_STATUS}" == "LOCAL_FOUND" || "${ALIAS_EXISTS}" == true ]]; then
  log_warn "State/identity mismatch or expired remote org detected for '${TARGET_ORG}'."
  log_step "Purging stale local auth & alias for '${TARGET_ORG}' to enforce clean sync..."

  sf org logout     --target-org "${TARGET_ORG}"     --no-prompt >/dev/null 2>&1 || true

  sf alias unset "${TARGET_ORG}" >/dev/null 2>&1 || true
  REMOTE_ALIVE=false

  log_step "Stale local org '${TARGET_ORG}' deleted cleanly. Proceeding with fresh authentication & restore..."

else
  log_step "Neither local nor remote org exists for '${TARGET_ORG}'. Proceeding with fresh authentication & restore..."
fi

# --- 8. Authenticate Replacement Org & Verify Exact Username/URL Match ---
if [[ "${REMOTE_ALIVE}" == false ]]; then
  log_info "3. Authenticating '${TARGET_ORG}' via browser OAuth..."
  log_step "URL: ${RESOLVED_URL}"

  if [[ -n "${RESOLVED_USER}" ]]; then
    log_step "Please log in as: ${RESOLVED_USER}"
  fi

  sf org login web     --instance-url "${RESOLVED_URL}"     --alias "${TARGET_ORG}"

  POST_LOGIN_FILE=$(mktemp "/tmp/sf_post_login_XXXXXX.json")
  if ! sf org display     --target-org "${TARGET_ORG}"     --json > "${POST_LOGIN_FILE}" 2>/dev/null; then
    rm -f "${POST_LOGIN_FILE}" || true
    log_error "Authentication failed for '${TARGET_ORG}'."
  fi

  AUTHED_INFO=$(
    python3 - "${POST_LOGIN_FILE}" <<'PY'
import sys
import json

with open(sys.argv[1], "r", encoding="utf-8") as f:
    text = f.read()
start = text.find("{")
res = json.loads(text[start:]).get("result", {}) if start != -1 else {}

user = (res.get("username") or "").strip()
url = (res.get("instanceUrl") or "").strip().rstrip("/")
print(f"{user}|{url}")
PY
  )
  rm -f "${POST_LOGIN_FILE}" || true

  IFS='|' read -r AUTHED_USER AUTHED_URL <<< "${AUTHED_INFO}"

  if [[ -n "${RESOLVED_USER}" && "${AUTHED_USER}" != "${RESOLVED_USER}" ]]; then
    log_warn "Authenticated user (${AUTHED_USER}) does not match expected username (${RESOLVED_USER})! Cleaning up mismatched session..."
    sf org logout       --target-org "${TARGET_ORG}"       --no-prompt >/dev/null 2>&1 || true
    sf alias unset "${TARGET_ORG}" >/dev/null 2>&1 || true
    log_error "Aborted due to username mismatch (logged in as '${AUTHED_USER}', expected '${RESOLVED_USER}')."
  fi

  if ! sf data query     --query "${HEARTBEAT_SOQL}"     --target-org "${TARGET_ORG}" >/dev/null 2>&1; then
    log_error "Remote API heartbeat failed for newly linked org '${TARGET_ORG}' (${AUTHED_URL})."
  fi

  log_step "Verified live connection as ${AUTHED_USER} @ ${AUTHED_URL}"
fi

# --- 9. Deploy Metadata (With Dry-Run Support) ---
if [[ -f "${WORK_DIR}/RESTORE_CHECKLIST.md" ]]; then
  log_step "Reminder: Ensure manual Setup toggles (Agentforce / Digital Experiences) from RESTORE_CHECKLIST.md are enabled in your target org."
fi

if [[ "${DRY_RUN}" == true ]]; then
  log_info "4. Running DRY-RUN metadata deployment validation against '${TARGET_ORG}'..."
  (
    cd "${WORK_DIR}"
    sf project deploy start       --source-dir force-app       --target-org "${TARGET_ORG}"       --dry-run       --ignore-conflicts
  )
  log_step "Dry-run metadata validation succeeded!"

else
  log_info "4. Deploying all metadata to '${TARGET_ORG}' (16GB Node heap active)..."
  (
    cd "${WORK_DIR}"
    sf project deploy start       --source-dir force-app       --target-org "${TARGET_ORG}"       --ignore-conflicts
  )
  log_step "Metadata deployment succeeded!"

  # --- 10. Auto-Assign Deployed Permission Sets ---
  log_info "5. Assigning deployed Permission Sets to '${TARGET_ORG}' user..."
  PERMSET_DIR="${WORK_DIR}/force-app/main/default/permissionsets"

  if [[ -d "${PERMSET_DIR}" ]]; then
    for PS_FILE in "${PERMSET_DIR}"/*.permissionset-meta.xml; do
      if [[ ! -e "${PS_FILE}" ]]; then
        continue
      fi

      PS_NAME=$(basename "${PS_FILE}" ".permissionset-meta.xml")
      log_step "Assigning Permission Set: ${PS_NAME}"

      if ! sf org assign permset         --name "${PS_NAME}"         --target-org "${TARGET_ORG}" >/dev/null 2>&1; then
        log_warn "Could not auto-assign Permission Set '${PS_NAME}' (may require specific license)."
      fi
    done
  else
    log_step "No custom Permission Sets found in backup."
  fi
fi

# --- 11. Ordered Parent-to-Child Data Import ---
if [[ "${SKIP_DATA}" == true ]]; then
  log_info "6. Skipping data import (--skip-data specified)."

elif [[ ! -d "${WORK_DIR}/data/json" ]]; then
  log_warn "No 'data/json' folder found in backup; skipping data import."

else
  log_info "6. Resolving parent-to-child dependency order for JSON data files..."

  ORDERED_FILES=$(
    python3 - "${WORK_DIR}/data/json" <<'PY'
import sys
import os
import json
import glob

json_dir = sys.argv[1]
files = sorted(glob.glob(os.path.join(json_dir, "*.json")))

BASE_PRIORITY = {
    "Account": 1,
    "Contact": 2,
    "Lead": 3,
    "Opportunity": 4,
    "Case": 5,
    "Task": 6,
    "Event": 7,
    "MessagingSession": 8,
}

records_by_obj = {}
file_by_obj = {}
deps_by_obj = {}

for fp in files:
    try:
        with open(fp, "r", encoding="utf-8") as f:
            payload = json.load(f)
        recs = payload.get("records", [])
        if not recs:
            continue

        obj_type = recs[0].get("attributes", {}).get("type")
        if not obj_type:
            continue

        records_by_obj[obj_type] = recs
        file_by_obj[obj_type] = fp
        deps_by_obj[obj_type] = set()
    except Exception:
        continue

id_prefix_to_obj = {}
for obj_type, recs in records_by_obj.items():
    for r in recs:
        ref_id = r.get("attributes", {}).get("referenceId", "")
        if ref_id:
            id_prefix_to_obj[ref_id] = obj_type

        rec_url = r.get("attributes", {}).get("url", "")
        if rec_url:
            sf_id = rec_url.rstrip("/").split("/")[-1]
            if len(sf_id) >= 3:
                id_prefix_to_obj[sf_id[:3]] = obj_type

for obj_type, recs in records_by_obj.items():
    for r in recs:
        for k, v in r.items():
            if k == "attributes" or not isinstance(v, str):
                continue

            if v.startswith("@"):
                ref_target = v[1:]
                parent = id_prefix_to_obj.get(ref_target)
                if parent and parent != obj_type:
                    deps_by_obj[obj_type].add(parent)

            elif len(v) in (15, 18) and v.isalnum():
                parent = id_prefix_to_obj.get(v[:3])
                if parent and parent != obj_type:
                    deps_by_obj[obj_type].add(parent)

visited = set()
ordered = []

def visit(node, stack):
    if node in visited or node in stack:
        return
    stack.add(node)
    for dep in sorted(deps_by_obj.get(node, []), key=lambda x: BASE_PRIORITY.get(x, 50)):
        visit(dep, stack)
    stack.remove(node)
    visited.add(node)
    ordered.append(node)

for obj in sorted(records_by_obj.keys(), key=lambda x: (BASE_PRIORITY.get(x, 50), x)):
    visit(obj, set())

for obj in ordered:
    print(f"{obj}|{file_by_obj[obj]}")
PY
  )

  if [[ -z "${ORDERED_FILES}" ]]; then
    log_step "No non-empty JSON record files found to import."

  elif [[ "${DRY_RUN}" == true ]]; then
    log_step "DRY-RUN: Would import tables in this parent-to-child order:"
    while IFS='|' read -r OBJ_NAME FILE_PATH; do
      if [[ -n "${OBJ_NAME}" ]]; then
        log_step "  [Preview] ${OBJ_NAME} ($(basename "${FILE_PATH}"))"
      fi
    done <<< "${ORDERED_FILES}"

  else
    while IFS='|' read -r OBJ_NAME FILE_PATH; do
      if [[ -z "${OBJ_NAME}" ]]; then
        continue
      fi

      log_step "Importing ${OBJ_NAME} from $(basename "${FILE_PATH}")..."
      if ! sf data import tree         --files "${FILE_PATH}"         --target-org "${TARGET_ORG}" >/dev/null 2>&1; then
        log_warn "Import reported warnings/errors for ${OBJ_NAME} (check duplicate rules or lookup IDs)."
      fi
    done <<< "${ORDERED_FILES}"
  fi
fi

# --- 12. Final Summary ---
log_info "Restore Process Complete!"

if [[ "${DRY_RUN}" == true ]]; then
  log_step "Mode       : DRY-RUN (No changes were written to '${TARGET_ORG}')"
else
  log_step "Target Org : ${TARGET_ORG}"
  log_step "Next Step  : Open Agentforce Builder in '${TARGET_ORG}' to verify Einstein/Agentforce is ON and activate your agent(s)."
fi
