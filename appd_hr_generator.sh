#!/usr/bin/env bash

# filename          : appd_hr_generator.sh
# description       : A script that creates AppDynamics health rules for backends via the AppD API.
# author            : Alexander Agbidinoukoun
# email             : [aagbidin@cisco.com](mailto:aagbidin@cisco.com)
# date              : 2026/04/14
# version           : 0.1
# usage             : ./appd_hr_generator.sh [-h] [-v] -c config_file
# notes             :
#   0.1: first release
#
#==============================================================================

set -Euo pipefail
DEBUG=false

#
# Prerequisites
#

if ! command -v jq >/dev/null; then
  echo "Please install jq to use this tool (sudo yum install -y jq)" >&2
  exit 1
fi

#
# Global Variables
#
PREV_IFS=$IFS
MY_IFS='|'
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" &>/dev/null && pwd -P)
log_file=$(echo ${BASH_SOURCE[0]} | sed 's/sh$/log/')
timestamp=$(date +%Y%m%d%H%M%S)

appd_oauth_token=''
appd_cookie_path=.appd_cookie
x_csrf_token=''

config=''
mode='default'
config_dir=''
appd_url=''
appd_account=''
appd_api_user=''
appd_api_password=''
appd_api_secret=''
appd_proxy=''
application_regex=''
template_files_regex=''
backend_regex=''
backend_placeholder='__BACKEND_NAME__'
replace_existing='false'
dry_run='false'
app_id=''
template_files=()

tmp_dir=$(mktemp -d)

#
# Template Functions
#

usage() {
  cat << EOF
Usage: $(basename "${BASH_SOURCE[0]}") [-h] [-v] -c config_file [-m mode]

Create AppDynamics health rules from JSON templates.

Available options:

-h, --help        Print this help and exit
-v, --verbose     Print script debug info
-c, --config      Path to config file
-m, --mode        Execution mode: default (default), backend

Config file parameters:
appd_url
appd_account
appd_api_user
appd_api_password   or appd_api_secret
application_regex
template_files_regex   (regex matched against template file names without extension, e.g. '.*' or 'backend')
backend_regex          (required only in backend mode)
backend_placeholder   (optional, default: __BACKEND_NAME__)
replace_existing      (optional, default: false)
dry_run               (optional, default: false)
appd_proxy            (optional)

EOF
  exit
}

setup_colors() {
  if [ -t 2 ] && [ -z "${NO_COLOR-}" ] && [ "${TERM-}" != "dumb" ]; then
    NOFORMAT='\033[0m' RED='\033[0;31m' GREEN='\033[0;32m' ORANGE='\033[0;33m' BLUE='\033[0;34m' PURPLE='\033[0;35m' CYAN='\033[0;36m' YELLOW='\033[0;33m'
  else
    NOFORMAT='' RED='' GREEN='' ORANGE='' BLUE='' PURPLE='' CYAN='' YELLOW=''
  fi
}

log() {
  echo >&2 -e "${1-}" >> ${log_file}
}

msg() {
  echo >&2 -e "${1-}"
}

die() {
  local msg=$1
  local code=${2-1}
  local date=$(date '+%Y-%m-%d %H:%M:%S')
  msg "${date}: ${RED}ERROR:${NOFORMAT} $msg"
  log "${date}: ERROR: $msg"
  exit $code
}

warn() {
  local msg=$1
  local date=$(date '+%Y-%m-%d %H:%M:%S')
  msg "${date}: ${YELLOW}WARN:${NOFORMAT} $msg"
  log "${date}: WARN: $msg"
}

info() {
  local msg=$1
  local date=$(date '+%Y-%m-%d %H:%M:%S')
  msg "${date}: ${GREEN}INFO:${NOFORMAT} $msg"
  log "${date}: INFO: $msg"
}

debug() {
  if [ "$DEBUG" = true ]; then
    local msg=$1
    local date=$(date '+%Y-%m-%d %H:%M:%S')
    msg "${date}: ${PURPLE}DEBUG:${NOFORMAT} $msg"
    log "${date}: DEBUG: $msg"
  fi
}

parse_params() {
  while :; do
    case "${1-}" in
    -h | --help) usage ;;
    -v | --verbose)
      set -x
      DEBUG=true
      ;;
    --no-color) NO_COLOR=1 ;;
    -c | --config)
      config="${2-}"
      shift
      ;;
    -m | --mode)
      mode="${2-}"
      shift
      ;;
    -?*) die "Unknown option: $1" ;;
    *) break ;;
    esac
    shift
  done

  args=("$@")

  [ -z "${config-}" ] && warn "Missing required parameter: config" && usage
  case "$mode" in
    default|backend) ;;
    *) die "Invalid mode: $mode (allowed: default, backend)" ;;
  esac
  return 0
}

setup_colors
parse_params "$@"

#
# Utility Functions
#

my_curl() {
  auth=$1; shift

  x_csrf_header=''
  [ ! -z "${x_csrf_token-}" ] && x_csrf_header="-H X-CSRF-TOKEN:$x_csrf_token"

  if [ "$auth" == "true" -a ! -z "${appd_oauth_token-}" ]; then
    curl -s -H "Authorization:Bearer $appd_oauth_token" ${appd_proxy} "$@"
  elif [ "$auth" == "true" -a ! -z "${appd_api_password-}" ]; then
    curl -s -u "${appd_api_user}@${appd_account}:${appd_api_password}" ${appd_proxy} --cookie $appd_cookie_path $x_csrf_header "$@"
  elif [ "$auth" == "true" -a ! -z "${appd_api_secret-}" ]; then
    curl -s -u "${appd_api_user}@${appd_account}:${appd_api_secret}" ${appd_proxy} "$@"
  else
    curl -s "$@"
  fi
}

get_appd_oauth_token() {
  response=$(my_curl true -X POST -H "Content-Type: application/x-www-form-urlencoded" \
  -d "grant_type=client_credentials&client_id=${appd_api_user}@${appd_account}&client_secret=${appd_api_secret}" \
  ${appd_url}/controller/api/oauth/access_token)

  [ -z "$(echo $response | grep "access_token\":")" ] && die "Could not retrieve oauth token: $response"
  echo -n $response | sed 's/[[:blank:]]//g' | sed -E 's/^.*"access_token":"([^"]*)".*$/\1/'
}

get_appd_cookie() {
  my_curl true --cookie-jar $appd_cookie_path ${appd_url}/controller/auth?action=login
  x_csrf_token="$(grep X-CSRF-TOKEN $appd_cookie_path | sed 's/^.*X-CSRF-TOKEN[[:blank:]]*\(.*\)$/\1/')"
  [ -z "$x_csrf_token" ] && warn "Could not retrieve AppDynamics login cookie"
}

url_encode() {
  jq -rn --arg v "$1" '$v|@uri'
}

sanitize_name() {
  echo "$1" | sed -E 's/[^A-Za-z0-9._-]/_/g'
}

render_template() {
  local template_path="$1"
  local backend_name="$2"
  local out_file="$3"
  local escaped_backend_name

  cp "$template_path" "$out_file"
  # Escape replacement metacharacters so names like "A&B" are rendered correctly.
  escaped_backend_name=$(printf '%s' "$backend_name" | sed 's/[&|\\]/\\&/g')
  sed -i "s|${backend_placeholder}|${escaped_backend_name}|g" "$out_file"
}

load_template_files() {
  local dir_path=''
  local template_path=''
  local template_name=''
  local -a matches=()

  if [ -d "$config_dir/templates" ]; then
    dir_path="$config_dir/templates"
  elif [ -d "$script_dir/templates" ]; then
    dir_path="$script_dir/templates"
  else
    die "Templates directory not found. Expected: $config_dir/templates or $script_dir/templates"
  fi

  shopt -s nullglob
  matches=("$dir_path"/*.json)
  shopt -u nullglob
  [ ${#matches[@]} -eq 0 ] && die "No JSON templates found in directory: $dir_path"

  for template_path in "${matches[@]}"; do
    template_name=$(basename "$template_path")
    template_stem="${template_name%.*}"
    if echo "$template_stem" | grep -Eq "$template_files_regex"; then
      template_files+=("$template_path")
    fi
  done

  [ ${#template_files[@]} -eq 0 ] && die "No templates matched template_files_regex: $template_files_regex"
}

get_matching_applications() {
  url="${appd_url}/controller/rest/applications?output=json"
  response=$(my_curl true "$url")

  jq -r --arg re "$application_regex" '.[] | select((.name // "") | test($re)) | [.id, .name] | @tsv' <<<"$response"
}

get_backends() {
  url="${appd_url}/controller/rest/applications/${app_id}/backends?output=json"
  response=$(my_curl true "$url")
  [ -z "$response" ] && die "Could not retrieve backends for application id $app_id"
  echo "$response"
}

list_health_rules() {
  url="${appd_url}/controller/alerting/rest/v1/applications/${app_id}/health-rules"
  my_curl true "$url"
}

find_existing_health_rule_id() {
  local rule_name="$1"
  response=$(list_health_rules)
  echo "$response" | jq -r --arg n "$rule_name" '.[] | select((.name // "") == $n) | .id' | head -n 1
}

delete_health_rule() {
  local rule_id="$1"
  url="${appd_url}/controller/alerting/rest/v1/applications/${app_id}/health-rules/$rule_id"
  response=$(my_curl true -X DELETE "$url")
  info "Deleted existing health rule id=$rule_id"
  debug "$response"
}

create_health_rule() {
  local payload_file="$1"
  local rule_name="$2"

  url="${appd_url}/controller/alerting/rest/v1/applications/${app_id}/health-rules"
  response=$(my_curl true -X POST -H "Content-Type: application/json" --data @"$payload_file" "$url")
  [ -z "$(echo $response | grep "id\":")" ] && die "Failed to create health rule: $response"
  rule_id=$(echo $response | sed 's/[[:blank:]]//g' | sed -E 's/^.*"id":([0-9]+).*$/\1/')
  info "Created health rule: $rule_name (id=$rule_id)"

}

trap cleanup SIGINT SIGTERM EXIT
cleanup() {
  trap - SIGINT SIGTERM EXIT
  [ -f "$appd_cookie_path" ] && rm -f "$appd_cookie_path"
  [ -d "$tmp_dir" ] && rm -rf "$tmp_dir"
}

init() {
  [ ! -r $config ] && die "$config is not readable"
  config_dir=$(cd "$(dirname "$config")" &>/dev/null && pwd -P)
  . $config

  # Backward compatibility for existing configs using application_name.
  if [ -z "${application_regex-}" ] && [ ! -z "${application_name-}" ]; then
    application_regex="^${application_name}$"
  fi

  [ -z "${appd_url-}" ] && die "Missing required config entry: appd_url"
  [ -z "${appd_account-}" ] && die "Missing required config entry: appd_account"
  [ -z "${appd_api_user-}" ] && die "Missing required config entry: appd_api_user"
  [ -z "${appd_api_password-}" ] && [ -z "${appd_api_secret-}" ] && die "Missing required config entry: appd_api_password or appd_api_secret"
  [ -z "${application_regex-}" ] && die "Missing required config entry: application_regex"
  [ -z "${template_files_regex-}" ] && die "Missing required config entry: template_files_regex"
  if [ "$mode" = "backend" ]; then
    [ -z "${backend_regex-}" ] && die "Missing required config entry for backend mode: backend_regex"
  fi

  [ -z "${backend_placeholder-}" ] && backend_placeholder="__BACKEND_NAME__"
  [ -z "${replace_existing-}" ] && replace_existing="false"
  [ -z "${dry_run-}" ] && dry_run="false"

  load_template_files

  [ ! -z "${appd_proxy-}" ] && appd_proxy="--proxy ${appd_proxy}"

  info "Running AppDynamics Backend Health Rule Creator"
  info "Using AppDynamics URL: ${appd_url}"
  info "Using mode: ${mode}"
  info "Using application regex: ${application_regex}"
  [ "$mode" = "backend" ] && info "Using backend regex: ${backend_regex}"
  info "Using template_files_regex: ${template_files_regex}"
  info "Using template files (${#template_files[@]}): ${template_files[*]}"
  info "Using placeholder: ${backend_placeholder}"
  info "Replace existing: ${replace_existing}"
  info "Dry run: ${dry_run}"

  if [ ! -z "${appd_api_secret-}" ]; then
    info "Retrieving AppDynamics oauth token at ${appd_url}"
    appd_oauth_token=$(get_appd_oauth_token)
  else
    info "Retrieving AppDynamics login cookie at ${appd_url}"
    get_appd_cookie
  fi

  return 0
}

process_rule_payload() {
  local rule_payload="$1"
  local context="$2"

  rule_name=$(jq -r '.name // empty' "$rule_payload")
  [ -z "$rule_name" ] && die "Template must contain a health rule name"

  info "Processing health rule: $rule_name ($context)"

  if [ "$dry_run" = "true" ]; then
    info "[DRY-RUN] Would create health rule: $rule_name ($context)"
    debug "$(cat "$rule_payload")"
    return
  fi

  if [ "$replace_existing" = "true" ]; then
    existing_id=$(find_existing_health_rule_id "$rule_name")
    if [ ! -z "$existing_id" ]; then
      info "Health rule already exists, deleting first: $rule_name ($existing_id)"
      delete_health_rule "$existing_id"
    fi
  fi

  create_health_rule "$rule_payload" "$rule_name"
}

apply_templates_default_mode() {
  local matched_app_name="$1"
  local template_path=''
  local template_name=''
  local template_name_no_ext=''
  local rule_payload=''

  for template_path in "${template_files[@]}"; do
    template_name=$(basename "$template_path")
    template_name_no_ext="${template_name%.*}"
    rule_payload="$tmp_dir/$(sanitize_name "$matched_app_name")_$(sanitize_name "$template_name_no_ext").json"

    # Default mode does not target backends; keep placeholder literal if present.
    cp "$template_path" "$rule_payload"
    process_rule_payload "$rule_payload" "application: $matched_app_name, template: $template_name, mode: default"
  done
}

apply_templates_backend_mode() {
  local matched_app_name="$1"
  local backends_json=''
  local backend_names=''
  local backend_name=''
  local template_path=''
  local template_name=''
  local template_name_no_ext=''
  local rule_payload=''

  backends_json="$tmp_dir/backends_$(sanitize_name "$matched_app_name")_${app_id}.json"
  get_backends > "$backends_json"

  backend_names=$(jq -r --arg re "$backend_regex" '.[] | select(.name | test($re)) | .name' "$backends_json")

  if [ -z "$backend_names" ]; then
    warn "No backends matched regex: $backend_regex for application: $matched_app_name"
    return
  fi

  while IFS= read -r backend_name; do
    [ -z "$backend_name" ] && continue

    for template_path in "${template_files[@]}"; do
      template_name=$(basename "$template_path")
      template_name_no_ext="${template_name%.*}"
      rule_payload="$tmp_dir/$(sanitize_name "$matched_app_name")_$(sanitize_name "$backend_name")_$(sanitize_name "$template_name_no_ext").json"
      render_template "$template_path" "$backend_name" "$rule_payload"
      process_rule_payload "$rule_payload" "application: $matched_app_name, backend: $backend_name, template: $template_name, mode: backend"
    done
  done <<< "$backend_names"
}

#
# Main
#

init

matching_apps=$(get_matching_applications)
if [ -z "$matching_apps" ]; then
  warn "No applications matched regex: $application_regex"
  exit 0
fi

while IFS=$'\t' read -r matched_app_id matched_app_name; do
  [ -z "$matched_app_id" ] && continue
  app_id="$matched_app_id"

  info "Processing application: $matched_app_name (id=$app_id)"

  if [ "$mode" = "backend" ]; then
    apply_templates_backend_mode "$matched_app_name"
  else
    apply_templates_default_mode "$matched_app_name"
  fi
done <<< "$matching_apps"