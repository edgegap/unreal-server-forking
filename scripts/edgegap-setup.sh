#!/usr/bin/env bash
# Sets up the Edgegap side of this guide through the Edgegap API, no dashboard needed:
#   registry -> short-lived credentials -> docker push -> app + version (ports 7777-7779 UDP)
#
#   export EDGEGAP_API_TOKEN="token <your API token>"   # dashboard: User Settings > Tokens
#   ./scripts/edgegap-setup.sh --image forkproof:local    # the image built from the Dockerfile
#
# Options: --image <local image>   push it and create the app version (omit to only prepare the registry and the app)
#          --tag <tag>             image tag and version name, default: UTC YYYYMMDD-HHMM
#          --app <name>            default: unreal-server-forking
#          --memory <MB>           version memory for the parent and all children, default: 1024
# Needs curl and jq. The short-lived credentials are deleted right after the push.
set -euo pipefail

IMAGE="${IMAGE:-}"; TAG="${EDGEGAP_TAG:-$(date -u +%Y%m%d-%H%M)}"
APP="${EDGEGAP_APP:-unreal-server-forking}"; MEMORY="${EDGEGAP_MEMORY:-1024}"
while [ $# -gt 0 ]; do
  case "$1" in
    --image) IMAGE="$2"; shift 2;; --tag) TAG="$2"; shift 2;; --app) APP="$2"; shift 2;;
    --memory) MEMORY="$2"; shift 2;;
    *) echo "Unknown option $1" >&2; exit 1;;
  esac
done
: "${EDGEGAP_API_TOKEN:?Set EDGEGAP_API_TOKEN (the value starts with \"token \").}"
AUTH="$EDGEGAP_API_TOKEN"; case "$AUTH" in token\ *|Bearer\ *) ;; *) AUTH="token $AUTH";; esac
API="${EDGEGAP_API_URL:-https://api.edgegap.com}"
command -v jq >/dev/null || { echo "jq is required (https://jqlang.github.io/jq/)" >&2; exit 1; }

# call METHOD PATH [JSON]: sets CODE and BODY; fails on >= 400 unless the status is in $OK
call() {
  local method="$1" path="$2" body="${3:-}" out
  if [ -n "$body" ]; then
    out="$(curl -sS -X "$method" "$API$path" -H "authorization: $AUTH" -H 'content-type: application/json' -d "$body" -w '\n%{http_code}')"
  else
    out="$(curl -sS -X "$method" "$API$path" -H "authorization: $AUTH" -w '\n%{http_code}')"
  fi
  CODE="${out##*$'\n'}"; BODY="${out%$'\n'*}"
  if [ "$CODE" -ge 400 ] && [[ " ${OK:-} " != *" $CODE "* ]]; then echo "$method $path -> $CODE ${BODY:0:400}" >&2; exit 1; fi
}

call POST /v3/container-registry
HOST="$(jq -r '.registry_host // "registry.edgegap.com"' <<<"$BODY")"; PROJECT="$(jq -r .project <<<"$BODY")"
echo "Registry: $HOST/$PROJECT"
OK=409 call POST /v1/app "$(jq -n --arg n "$APP" '{name:$n,is_active:true,image:"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="}')"
echo "App: $APP"
if [ -z "$IMAGE" ]; then echo "No --image given: registry and app are ready; run again with --image to push and create the version."; exit 0; fi

call POST /v3/container-registry/short-lived-credentials '{"label":"unreal-server-forking-setup"}'
CID="$(jq -r .id <<<"$BODY")"; CUSER="$(jq -r .username <<<"$BODY")"; CSECRET="$(jq -r .secret <<<"$BODY")"
REMOTE="$HOST/$PROJECT/$APP:$TAG"
cleanup() { OK=404 call DELETE "/v3/container-registry/short-lived-credentials/$CID" || true; docker logout "$HOST" >/dev/null 2>&1 || true; }
trap cleanup EXIT
docker tag "$IMAGE" "$REMOTE"
for i in 1 2 3 4; do # new credentials can take a few seconds to be accepted
  printf '%s' "$CSECRET" | docker login "$HOST" --username "$CUSER" --password-stdin
  docker push "$REMOTE" && break
  [ "$i" = 4 ] && { echo "docker push failed" >&2; exit 1; }
  sleep 5
done
cleanup; trap - EXIT

# One UDP port per forked child (launch.sh: child i listens on 7776+i). Restart policy never: the deployment
# stops when launch.sh exits, which it does when no child is left.
OK=404 call PATCH "/v1/app/$APP/version/$TAG" "$(jq -n --arg t "$TAG" --arg i "$PROJECT/$APP" '{docker_tag:$t,docker_image:$i}')"
if [ "$CODE" = 404 ]; then
  call POST "/v1/app/$APP/version" "$(jq -n --arg t "$TAG" --arg h "$HOST" --arg i "$PROJECT/$APP" --argjson m "$MEMORY" \
    '{name:$t,is_active:true,docker_repository:$h,registry_profile:"Edgegap",docker_image:$i,docker_tag:$t,
      req_cpu:1024,req_memory:$m,req_video:0,max_duration:30,restart_policy:"never",termination_grace_period_seconds:5,
      ports:[range(1;4) as $n | {port:(7776+$n),protocol:"UDP",to_check:true,tls_upgrade:false,name:"server\($n)"}],
      envs:[{key:"STATUS_EVERY",value:"60",is_hidden:false}]}')"
fi
echo "Version: $TAG (server1..server3 = 7777-7779/UDP, 1 vCPU / $MEMORY MB)"
echo "Deploy it: curl -X POST $API/v1/deploy -H \"authorization: \$EDGEGAP_API_TOKEN\" -H 'content-type: application/json' \\"
echo "  -d '{\"app_name\":\"$APP\",\"version_name\":\"$TAG\",\"ip_list\":[\"<your public IP>\"]}'"
