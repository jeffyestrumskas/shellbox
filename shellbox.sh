#!/usr/bin/env bash
set -euo pipefail

# The whole script is one { ... } block, so bash reads all of it before running
# any of it; editing this file while a box is open can't derail the running copy.
{

# Resolve this script's own directory so --agent can find the agents/ config
# templates that ship next to it, regardless of the caller's CWD (shellbox.sh
# is meant to live in $PATH).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Defaults
IMAGE_REPO="shellbox-dev"
PROFILE="default"                 # controls image tag: shellbox-dev:<PROFILE>
WORKDIR="/home/dev/work"

# Claude Code toggles: pre-accept its sandbox dialogs, and privacy (1=on, 0=off).
# Applied to the container's config at startup by the entrypoint helper, so
# toggling these takes effect on the next run with NO rebuild needed.
SHELLBOX_TRUST_WORKDIR=1              # skip the "trust this folder?" dialog
SHELLBOX_ACCEPT_BYPASS_PERMISSIONS=1  # skip the "Bypass Permissions mode" warning
SHELLBOX_SKIP_FULLSCREEN_UPSELL=1     # skip the "try fullscreen mode?" prompt (every fresh box)
SHELLBOX_SKIP_WEBFETCH_PREFLIGHT=1    # don't send WebFetch hostnames to Anthropic's blocklist check

IMAGE_NAME=""                     # set after arg parsing
CONTAINER_NAME=""                 # --container-name, else shellbox-$$ when a helper needs one
NO_BUILD=0
CUSTOM_IMAGE=0                    # 1 with --image (no shellbox entrypoint guaranteed)
REBUILD=0
USE_RUNSC=0                       # opt-in: run under gVisor (--runtime=runsc)
USE_BOXWALL=0                       # opt-in: route egress through the boxwall proxy
BOXWALL_NAME=""                       # boxwall namespace to attach to; required with --boxwall (see boxwall.sh)
ALLOW_INSTALL=0                   # opt-in: relaxed in-box sandbox (see --allow-install below)
PIDS_LIMIT=4096                   # fork-bomb guard (every box)
AGENT="claude"                    # which agent to install (see --agent); default claude when none given
SUPPORTED_AGENTS="claude pi"      # valid values for --agent
USE_BOXWATCH=0                    # opt-in: record activity via the out-of-box boxwatch
BOXWATCH_NAME=""                      # boxwatch to register with; required with --boxwatch (see boxwatch.sh)
ALLOW_LOCAL_HOST=0                # opt-out: --allow-local-host disables the default host-egress block
LOCKDOWN_TIMEOUT=200              # entrypoint gate: N * 0.1s before fail-closed refuse (20s)

# --iron-proxy [DIR]: an iron-proxy sidecar adds an API key to requests for the hosts in
# DIR/hosts, so the key never enters the box. The release is pinned by version and by
# the SHA-256 of its archive (github.com/paradigmxyz/iron-proxy, Apache-2.0); a new
# version moves all three values together.
IRON_DIR=""                       # --iron-proxy [DIR] (empty: off)
IRON_DIR_DEFAULTED=0              # 1: --iron-proxy without DIR, so IRON_DIR is the default
IRON_VERSION="0.61.0"
IRON_SHA256_AMD64="30820ba357b19a41ca6eda77caf7c7105cbd0444343d804711c57b8ae7a3c6a9"
IRON_SHA256_ARM64="824441e4982f2ddbd14afa26dfb72a3e61259ab277cdab586e24e1ecd54cca52"
IRON_IMAGE="shellbox-iron-proxy:${IRON_VERSION}"
# DIR when --iron-proxy has none: $XDG_CONFIG_HOME/shellbox/iron-proxy if that
# variable is an absolute path, else ~/.config/shellbox/iron-proxy. No box may mount
# either place, with or without the flag.
IRON_HOME_DEFAULT_DIR="${HOME}/.config/shellbox/iron-proxy"
if [[ "${XDG_CONFIG_HOME:-}" == /* ]]; then
  IRON_DEFAULT_DIR="${XDG_CONFIG_HOME%/}/shellbox/iron-proxy"
else
  IRON_DEFAULT_DIR="${IRON_HOME_DEFAULT_DIR}"
fi
# Session CA, generated hosts file and logs. Not under ~/.shellbox: boxwall's
# console mounts that folder. No box may mount this one either.
IRON_STATE_DIR="${HOME}/.local/state/shellbox-iron-proxy"
IRON_METRICS_LISTEN="127.0.0.1:19090"   # iron-proxy's health listener; on by default
# Upstream addresses iron-proxy refuses to connect to: its defaults (loopback, cloud
# metadata) plus private, link-local and carrier-grade NAT ranges.
IRON_DENY_CIDRS="127.0.0.0/8,::1/128,169.254.0.0/16,fe80::/10,fd00:ec2::254/128,fd20:ce::254/128,0.0.0.0/8,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,100.64.0.0/10,fc00::/7"
IRON_HOSTS=()                     # names from DIR/hosts
IRON_SECRETS=()                   # files in DIR/secrets
IRON_BLOCK_ENV=()                 # variables never passed to the box under --iron-proxy
# HOST=VARIABLE: a client in the box that will not call HOST unless VARIABLE is set
# (pi's Venice extension). When a secrets rule targets HOST, the box gets VARIABLE set
# to IRON_PLACEHOLDER, never the real key; iron-proxy's header injection replaces the
# header the client builds from it. The host's own VARIABLE is not forwarded then.
IRON_PLACEHOLDER_MAP=( "api.venice.ai=VENICE_API_KEY" )
IRON_PLACEHOLDER="iron-proxy-injects-the-real-key"
IRON_PLACEHOLDER_ENV=()           # variables the box gets as IRON_PLACEHOLDER
IRON_NAME=""                      # sidecar container (and, without --boxwall, its network)
IRON_SESSION=""
IRON_LOG=""
IRON_STARTED=0
IRON_NET_CREATED=0
IRON_BOX_ARGS=()

EXTRA_MOUNTS=()
PORTS=()
NETWORKS=()

# Preset env vars always injected into the container.
# These go FIRST so that any user-supplied `-e KEY=VALUE` (appended later)
# overrides them — Docker honors the last `-e` for a given key.
DEFAULT_ENV_VARS=(
  # Generic opt-outs honored by many tools
  "DO_NOT_TRACK=1"
  "DISABLE_TELEMETRY=1"

  # Claude Code (CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC is the umbrella switch)
  "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1"
  "DISABLE_ERROR_REPORTING=1"
  "DISABLE_BUG_COMMAND=1"
  "DISABLE_NON_ESSENTIAL_MODEL_CALLS=1"
  "CLAUDE_CODE_DISABLE_OFFICIAL_MARKETPLACE_AUTOINSTALL=1"   # not covered by the umbrella

  # pi (PI_OFFLINE is the umbrella; to opt out, `unset` it — any value counts as set)
  "PI_SKIP_VERSION_CHECK=1"
  "PI_TELEMETRY=0"
  "PI_OFFLINE=1"

  # Node / JS ecosystem
  "NEXT_TELEMETRY_DISABLED=1"
  "NUXT_TELEMETRY_DISABLED=1"
  "GATSBY_TELEMETRY_DISABLED=1"
  "ASTRO_TELEMETRY_DISABLED=1"
  "TURBO_TELEMETRY_DISABLED=1"
  "STORYBOOK_DISABLE_TELEMETRY=1"
  "SAM_CLI_TELEMETRY=0"

  # Python / data tooling
  "SCARF_ANALYTICS=false"           # Scarf-instrumented pkgs (e.g. some PyPI/npm)

  # Runtime / host-derived (interpolated at definition time)
  "TERM=${TERM:-xterm-256color}"
  "PIP_NO_CACHE_DIR=1"
  "SHELLBOX_TRUST_WORKDIR=${SHELLBOX_TRUST_WORKDIR}"
  "SHELLBOX_ACCEPT_BYPASS_PERMISSIONS=${SHELLBOX_ACCEPT_BYPASS_PERMISSIONS}"
  "SHELLBOX_SKIP_FULLSCREEN_UPSELL=${SHELLBOX_SKIP_FULLSCREEN_UPSELL}"
  "SHELLBOX_SKIP_WEBFETCH_PREFLIGHT=${SHELLBOX_SKIP_WEBFETCH_PREFLIGHT}"
)

# User `-e/--env` flags are appended to this during arg parsing.
ENV_VARS=("${DEFAULT_ENV_VARS[@]}")

# Forward host's Anthropic API key into the sandbox (by name, so the value stays off
# the docker command line). Off by default: Claude uses the copied ~/.claude login.
FORWARD_ANTHROPIC_API_KEY=0
[[ "${FORWARD_ANTHROPIC_API_KEY}" -eq 1 && -n "${ANTHROPIC_API_KEY:-}" ]] && \
  ENV_VARS+=( "ANTHROPIC_API_KEY" )

# pi boxes: model-provider settings forwarded when set (export them in your shell rc).
# Ollama (Cloud, or a LAN server at OLLAMA_LAN_URL) and Venice models come from the
# bundled agents/pi/extensions; OpenRouter is built into pi. The default model is the first entry whose <PROVIDER>_API_KEY is
# set, unless your pi settings already name one (OpenRouter: pi picks its own).
PI_FORWARD_ENV=( OLLAMA_API_KEY OLLAMA_LAN_URL VENICE_API_KEY OPENROUTER_API_KEY )
PI_DEFAULT_MODELS="ollama/deepseek-v4-pro:0813 venice/deepseek-v4-pro-0813"

# Grab host UID/GID once
HOST_UID="$(id -u)"
HOST_GID="$(id -g)"

usage() {
  cat <<'EOF'
Usage: ./shellbox.sh [options] [-- command...]

Single-file dev sandbox: mounts the current dir to /home/dev/work as the host
UID/GID, runs Claude Code by default, and removes the container on exit.

Options:
  -n, --profile NAME        Per-project image tag (shellbox-dev:NAME)
  -v, --volume SRC:DST[:ro] Extra volume mount (repeatable); a bare SRC name is a
                            named Docker volume, ./SRC a local dir
  -e, --env KEY[=VALUE]     Extra env var (repeatable); a bare KEY forwards the value
                            from the host without putting it on the docker command line
  -p, --port HOST:CONTAINER Publish a port (repeatable)
  -N, --network NAME        Connect to a Docker network (repeatable)
  --container-name NAME     Explicit container name
  --image IMAGE             Full image override; takes precedence over --profile
  --rebuild                 Clean rebuild with a fresh base image and agent
  --no-build                Skip build; assume the image exists
  -h, --help                Show help

Security / isolation:
  --allow-local-host        Let the box reach services on the host (blocked by
                            default; no effect under --boxwall).
  --allow-install           Let the agent sudo/apt-install and run freely INSIDE the
                            box (it still cannot escape to the host).
  --boxwall NAME            Route all egress through the running boxwall NAME
                            (interactive firewall). --boxwall-name NAME is the same.
  --runsc                   Run under gVisor if the runsc runtime is registered.
                            Conflicts with --boxwall and --boxwatch.
  --boxwatch NAME           Record file/network/process activity via the running
                            boxwatch NAME (out-of-box eBPF). --boxwatch-name NAME is
                            the same.
  --iron-proxy [DIR]        Start an iron-proxy sidecar that adds the API key in
                            DIR/secrets to requests for the hosts in DIR/hosts, as
                            DIR/proxy.yaml allows. The key stays on the host side.
                            DIR defaults to ~/.config/shellbox/iron-proxy
                            ($XDG_CONFIG_HOME/shellbox/iron-proxy if set). The next
                            word is DIR only if it is an existing folder;
                            --iron-proxy=DIR always is. Put a command after --.

Agents:
  --agent NAME              Agent to install: claude (default) or pi. Uses the host
                            config (~/.claude or ~/.pi/agent).

Examples:
  ./shellbox.sh                                      # Claude Code in the current dir
  ./shellbox.sh --agent pi                           # pi (pi.dev) instead of Claude Code
  ./shellbox.sh -n projectA -p 8000:8000             # named profile, publish a port
  ./shellbox.sh -- python3 -m http.server 8000       # run a one-off command
  ./shellbox.sh --allow-install --boxwall proj-a     # autonomous agent, egress gated
EOF
}

abs_host_path() {
  local p="$1"

  # Expand ~ manually
  if [[ "$p" == "~" ]]; then p="$HOME"; fi
  if [[ "$p" == "~/"* ]]; then p="$HOME/${p:2}"; fi

  if [[ "$p" == /* ]]; then
    printf '%s\n' "$p"
    return 0
  fi

  local dir base
  dir="$(dirname "$p")"
  base="$(basename "$p")"
  (cd "$dir" 2>/dev/null && printf '%s/%s\n' "$(pwd)" "$base") || true
}

sha256_file() {
  local f="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$f" | awk '{print $1}'
  else
    shasum -a 256 "$f" | awk '{print $1}'
  fi
}

# True if container $1 is running and is a shellbox $2 (labelled shellbox.role=$2, or
# an unlabelled one from before labels that runs image $3), so a same-named
# container of another kind is never mistaken for it.
service_up() {
  local info
  info="$(docker container inspect -f '{{.State.Running}}|{{index .Config.Labels "shellbox.role"}}|{{.Config.Image}}' "$1" 2>/dev/null)" || return 1
  case "$info" in
    "true|$2|"*|"true||$3:"*|"true|<no value>|$3:"*) return 0 ;;
  esac
  return 1
}

extract_dockerfile() {
  # Prints everything after the marker
  awk 'found{print} /^__SHELLBOX_DOCKERFILE__$/ {found=1}' "$0"
}

# SHELLBOX_DRY_RUN=1: print every docker command (to SHELLBOX_DRY_RUN_LOG, else
# stderr) instead of running it, answering the few queries shellbox makes with fixed
# values. Nothing is built, started or downloaded. For offline tests (tests/).
SHELLBOX_DRY_RUN="${SHELLBOX_DRY_RUN:-0}"
DRY_STATE=""
# Deletes the dry run's scratch folder, and only a folder that mktemp made under /tmp.
# shellcheck disable=SC2329  # called from the EXIT trap
dry_state_rm() {
  if [[ "${DRY_STATE:-}" == /tmp/shellbox-dry.?????? && -d "${DRY_STATE}" && ! -L "${DRY_STATE}" ]]; then
    rm -rf -- "${DRY_STATE:?}"
  fi
  return 0
}
if [[ "${SHELLBOX_DRY_RUN}" == 1 ]]; then
  DRY_STATE="$(mktemp -d /tmp/shellbox-dry.XXXXXX)" || exit 2
  [[ "${DRY_STATE}" == /tmp/shellbox-dry.?????? && -d "${DRY_STATE}" && ! -L "${DRY_STATE}" ]] \
    || { echo "Error: dry run: no scratch folder under /tmp." >&2; exit 2; }
  trap dry_state_rm EXIT   # replaced by cleanup() once that is set
  docker() {
    local log="${SHELLBOX_DRY_RUN_LOG:-/dev/stderr}" fmt="" prev="" a name
    { printf '+ docker'; printf ' %q' "$@"; printf '\n'; } >> "${log}"
    for a in "$@"; do
      [[ "${prev}" == "-f" || "${prev}" == "--format" ]] && fmt="${a}"
      prev="${a}"
    done
    name="${*: -1}"
    case "$1" in
      run)
        if [[ " $* " == *" shellbox.role=iron-proxy "* ]]; then
          : > "${DRY_STATE}/iron.env"; : > "${DRY_STATE}/iron.capadd"
          prev=""
          for a in "$@"; do
            case "${prev}" in
              -e) printf '%s\n' "${a}" >> "${DRY_STATE}/iron.env" ;;
              --user) printf '%s\n' "${a}" > "${DRY_STATE}/iron.user" ;;
              --cap-add) printf '%s\n' "${a}" >> "${DRY_STATE}/iron.capadd" ;;
            esac
            prev="${a}"
          done
        fi
        if [[ " $* " == *" /etc/ssl/certs/ca-certificates.crt "* && "$*" == *"--entrypoint cat"* ]]; then
          printf '%s\n' '-----BEGIN CERTIFICATE-----' 'ZHJ5LXJ1bg==' '-----END CERTIFICATE-----'
        fi
        return 0 ;;
      exec)
        [[ " $* " == *" cat /etc/hosts "* ]] && printf '127.0.0.1\tlocalhost\n::1\tlocalhost ip6-localhost\n172.17.0.2\tdryrunhost\n'
        return 0 ;;
      info)
        case "${fmt}" in
          *Runtimes*) echo '{"runc":{},"runsc":{}}' ;;
          *Architecture*) echo x86_64 ;;
        esac
        return 0 ;;
      image) return 1 ;;
      rm) printf '%s\n' "${name}" >> "${DRY_STATE}/removed"; return 0 ;;
      ps)
        # SHELLBOX_DRY_RUN_EXISTING: names of sidecars that "exist" for the tests.
        if [[ "$*" == *"shellbox.role=iron-proxy"* ]]; then
          for a in ${SHELLBOX_DRY_RUN_EXISTING:-}; do printf '%s\n' "${a}"; done
        fi
        return 0 ;;
      container)
        _dry_exists=0
        case " ${SHELLBOX_DRY_RUN_EXISTING:-} " in *" ${name} "*) _dry_exists=1 ;; esac
        if [[ -f "${DRY_STATE}/removed" ]] && grep -qxF -- "${name}" "${DRY_STATE}/removed"; then _dry_exists=0; fi
        case "${fmt}" in
          *State.Running*Labels*)
            case "${name}" in
              *-ctl) echo "true|boxwall-ctl|shellbox-boxwall:latest" ;;
              *-watch) echo "true|boxwatch|shellbox-boxwatch:latest" ;;
              *) echo "true|boxwall|shellbox-boxwall:latest" ;;
            esac ;;
          *shellbox.iron.pid*) (( _dry_exists )) || return 1; echo "${SHELLBOX_DRY_RUN_IRON_PID:-1}" ;;
          *shellbox.iron.host*) (( _dry_exists )) || return 1; uname -n ;;
          *shellbox.iron.box*) (( _dry_exists )) || return 1; echo "" ;;
          *Config.Env*) cat "${DRY_STATE}/iron.env"; echo "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" ;;
          *Config.User*) cat "${DRY_STATE}/iron.user" ;;
          *CapAdd*) wc -l < "${DRY_STATE}/iron.capadd" | tr -d ' ' ;;
          *NetworkSettings*) echo 172.30.0.2 ;;
          *State.Status*) echo running ;;
          *State.Running*) echo false ;;
          *Config.Hostname*) echo dryrunhost ;;
          *NetworkMode*) echo "/dryrun-other default" ;;
          *.Id*) echo dryrunid ;;
          "") (( _dry_exists )) || return 1 ;;
        esac
        return 0 ;;
    esac
    return 0
  }
fi

# ---- --iron-proxy helpers --------------------------------------------------------
iron_fail() { echo "Error: --iron-proxy: $*" >&2; exit 2; }

# Absolute path of $1 with symlinks resolved, for the parts that exist ("~" and
# relative paths are expanded). Prints nothing if it can't tell (a ".." past a
# missing folder), which callers treat as "might overlap".
phys_path() {
  local p="$1" rest="" n=0 t
  [[ "$p" == \~ ]] && p="${HOME}"
  [[ "$p" == \~/* ]] && p="${HOME}/${p:2}"
  [[ "$p" == /* ]] || p="$(pwd)/$p"
  while [[ -L "$p" && $n -lt 40 ]]; do
    t="$(readlink "$p")"; n=$((n+1))
    if [[ "$t" == /* ]]; then p="$t"; else p="$(dirname "$p")/$t"; fi
  done
  p="${p%/}"; [[ -n "$p" ]] || p=/
  while [[ ! -d "$p" ]]; do
    rest="/$(basename "$p")${rest}"
    p="$(dirname "$p")"
  done
  case "${rest}/" in */../*|*/./*) return 0 ;; esac
  p="$(cd -P "$p" && pwd -P)"
  printf '%s%s\n' "${p%/}" "${rest}"
}

# True if $1 and $2 are the same folder or one contains the other (or either is unknown).
paths_overlap() {
  [[ -z "$1" || -z "$2" ]] && return 0
  [[ "$1/" == "$2/"* || "$2/" == "$1/"* ]]
}

file_mode() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }
file_uid()  { stat -c '%u' "$1" 2>/dev/null || stat -f '%u' "$1"; }

# Host paths the box will mount: the work folder and every -v source that is a path.
box_mount_sources() {
  local m host
  pwd -P
  for m in ${EXTRA_MOUNTS[@]+"${EXTRA_MOUNTS[@]}"}; do
    host="${m%%:*}"
    case "$host" in
      */*|.*|\~*) printf '%s\n' "$(phys_path "$host")" ;;
    esac
  done
}

# Prints the key in secret file $1 without trailing line breaks (an editor or
# `echo` adds one; it must not reach the Authorization header).
iron_secret_value() {
  local s
  s="$(cat "$1")"
  while [[ "$s" == *$'\r' || "$s" == *$'\n' ]]; do s="${s%?}"; done
  printf '%s' "$s"
}

# True if $1 (a value) contains the bytes of any secret in DIR/secrets.
iron_has_secret() {
  local f
  for f in ${IRON_SECRETS[@]+"${IRON_SECRETS[@]}"}; do
    if printf '%s' "$1" | grep -aF -e "$(iron_secret_value "$f")" >/dev/null; then return 0; fi
  done
  return 1
}

# Refuse a proxy.yaml that does more than the allowlist and secrets rules shellbox
# expects. A deliberately small YAML subset is accepted (block style, one key per
# line, flow lists of plain scalars); anything else is refused rather than guessed at.
# Prints the host of each secrets rule, one per line.
iron_check_yaml() {
  local yaml="$1" hostlist secretlist
  hostlist="${IRON_HOSTS[*]}"
  secretlist=""
  local f; for f in "${IRON_SECRETS[@]}"; do secretlist+="${f##*/} "; done
  awk -v hostlist="${hostlist}" -v secretlist="${secretlist}" '
    BEGIN {
      q = sprintf("%c", 39)
      n = split(hostlist, h, " "); for (i = 1; i <= n; i++) okhost[h[i]] = 1
      n = split(secretlist, s, " "); for (i = 1; i <= n; i++) oksecret[s[i]] = 1
      n = split("transforms log level name config rules host methods paths secrets source type path inject header formatter require_tls", k, " ")
      for (i = 1; i <= n; i++) okkey[k[i]] = 1
      cur = ""; listparent = ""; bad = 0; srules = 0; stls = 0; shosts = 0; ssources = 0
    }
    function fail(m) { printf "  proxy.yaml line %d: %s\n", NR, m > "/dev/stderr"; bad = 1 }
    function unq(v) {
      sub(/^ +/, "", v); sub(/ +$/, "", v)
      if ((v ~ /^".*"$/) || (substr(v, 1, 1) == q && substr(v, length(v), 1) == q)) v = substr(v, 2, length(v) - 2)
      return v
    }
    {
      line = $0
      if (line ~ /\t/) { fail("tab character"); next }
      if (line ~ /^ *#/ || line ~ /^ *$/) next
      sub(/ +#.*$/, "", line)
      if (line ~ /^(---|\.\.\.)/ || line ~ /^%/) { fail("directives and multiple documents are not supported"); next }
      match(line, /^ */); indent = RLENGTH; rest = substr(line, indent + 1)
      item = 0
      if (rest ~ /^- /) { item = 1; rest = substr(rest, 3); sub(/^ +/, "", rest); indent += 2 }
      else if (rest == "-") { fail("empty list item"); next }
      if (rest ~ /^[A-Za-z_][A-Za-z0-9_]*:( |$)/) {
        key = rest; sub(/:.*/, "", key)
        raw = rest; sub(/^[^:]*:/, "", raw); sub(/^ +/, "", raw)
      } else if (item) {
        key = ""; raw = rest
      } else { fail("not understood: " rest); next }
      c = substr(raw, 1, 1)
      if (c == "&" || c == "*" || c == "!" || c == "|" || c == ">" || c == "{" || c == "@" || c == "`") { fail("anchors, aliases, tags, block scalars and flow mappings are not supported"); next }
      nv = 0; split("", vals); vals[1] = ""
      if (c == "[") {
        if (raw !~ /^\[[^][{}:]*\]$/) { fail("only flow lists of plain values are supported"); next }
        body = substr(raw, 2, length(raw) - 2); nv = split(body, vals, ",")
        for (i = 1; i <= nv; i++) vals[i] = unq(vals[i])
      } else if (raw != "") { nv = 1; vals[1] = unq(raw) }
      if (key == "") {
        # A plain list value: only under methods: or paths:
        if (listparent != "methods" && listparent != "paths") { fail("unexpected list value: " raw); next }
        if (c == "[") { fail("nested lists are not supported"); next }
        next
      }
      if (!(key in okkey)) { fail("key not allowed: " key); next }
      if (indent == 0 && key != "transforms" && key != "log") { fail("top-level key not allowed: " key); next }
      if (indent > 0 && (key == "transforms" || key == "log")) { fail(key " must be at the top level"); next }
      listparent = (raw == "") ? key : ""
      if (key == "name") {
        if (vals[1] != "allowlist" && vals[1] != "secrets") { fail("transform not allowed: " vals[1]); next }
        cur = vals[1]; next
      }
      if (key == "level") { if (vals[1] != "info" && vals[1] != "warn" && vals[1] != "error") fail("log level must be info, warn or error"); next }
      if (key == "type") { if (vals[1] != "file") fail("secret source must be type: file"); else if (cur == "secrets") ssources++; next }
      if (key == "path") {
        p = vals[1]
        if (p !~ /^\/run\/iron-proxy\/secrets\/[A-Za-z0-9_][A-Za-z0-9._-]*$/) { fail("secret path must be /run/iron-proxy/secrets/NAME"); next }
        sub(/^\/run\/iron-proxy\/secrets\//, "", p)
        if (!(p in oksecret)) fail("no file secrets/" p " in the --iron-proxy folder")
        next
      }
      if (key == "host") {
        if (!(vals[1] in okhost)) fail("host " vals[1] " is not listed in the hosts file")
        if (cur == "secrets") { shosts++; print vals[1] }
      }
      if (key == "require_tls") {
        if (vals[1] != "true") { fail("require_tls must be true"); next }
        if (cur == "secrets") stls++
      }
      if (cur == "secrets" && item && (key == "host" || key == "methods" || key == "paths" || key == "require_tls")) srules++
    }
    END {
      if (ssources == 0) fail("no secrets transform with a file source")
      if (srules == 0) fail("the secrets transform has no rules")
      if (stls != srules) fail("every secrets rule needs require_tls: true")
      if (shosts != srules) fail("every secrets rule needs a host")
      exit bad
    }' "${yaml}"
}

# Static checks of DIR, before anything runs (Security conditions 1, 6, 9).
iron_validate() {
  local raw="$1" d f name mode n line h src up e v rulehosts m
  for n in openssl curl tar; do
    command -v "$n" >/dev/null 2>&1 || iron_fail "needs '$n' on the host."
  done
  [[ -d "$raw" ]] || iron_fail "'$raw' is not a folder."
  d="$(phys_path "$raw")"
  [[ -n "$d" ]] || iron_fail "can't resolve '$raw'."
  IRON_DIR="$d"
  [[ "$(file_uid "$d")" == "${HOST_UID}" ]] || iron_fail "$d must be owned by you."
  [[ "$(file_mode "$d")" == 700 ]] || iron_fail "$d must be mode 0700 (chmod 700 '$d')."
  for f in proxy.yaml hosts; do
    [[ -f "$d/$f" && ! -L "$d/$f" ]] || iron_fail "$d/$f must be a regular file (not a symlink)."
    [[ "$(file_uid "$d/$f")" == "${HOST_UID}" ]] || iron_fail "$d/$f must be owned by you."
    mode="$(file_mode "$d/$f")"
    (( (8#${mode} & 8#022) == 0 )) || iron_fail "$d/$f must not be writable by group or others."
  done
  [[ -d "$d/secrets" && ! -L "$d/secrets" ]] || iron_fail "$d/secrets must be a folder (not a symlink)."
  [[ "$(file_uid "$d/secrets")" == "${HOST_UID}" ]] || iron_fail "$d/secrets must be owned by you."
  [[ "$(file_mode "$d/secrets")" == 700 ]] || iron_fail "$d/secrets must be mode 0700."
  IRON_SECRETS=()
  for f in "$d"/secrets/* "$d"/secrets/.[!.]* "$d"/secrets/..?*; do
    [[ -e "$f" || -L "$f" ]] || continue
    name="${f##*/}"
    [[ "$name" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] || iron_fail "secret file name '$name' is not allowed (letters, digits, . _ -)."
    [[ -f "$f" && ! -L "$f" ]] || iron_fail "secrets/$name must be a regular file (not a symlink)."
    [[ "$(file_uid "$f")" == "${HOST_UID}" ]] || iron_fail "secrets/$name must be owned by you."
    mode="$(file_mode "$f")"
    [[ "$mode" == 600 || "$mode" == 400 ]] || iron_fail "secrets/$name must be mode 0600 (chmod 600 '$f')."
    v="$(iron_secret_value "$f")"
    [[ "$v" != *$'\n'* && "$v" != *$'\r'* ]] || iron_fail "secrets/$name has a line break inside the key; one key per file."
    (( $(printf '%s' "$v" | wc -c) >= 8 )) || iron_fail "secrets/$name is shorter than 8 bytes."
    IRON_SECRETS+=( "$f" )
    up="$(printf '%s' "$name" | tr 'a-z.-' 'A-Z__')"
    IRON_BLOCK_ENV+=( "$up" "${up}_API_KEY" )
  done
  (( ${#IRON_SECRETS[@]} )) || iron_fail "$d/secrets holds no secret file."

  # Where DIR may not be: shared with the box (work folder, -v sources) or in
  # ~/.shellbox (mounted by boxwall's console) or the session folder.
  while IFS= read -r src; do
    paths_overlap "$src" "$d" && iron_fail "$d overlaps a folder the box mounts (${src:-unresolved -v source}); keep it outside the work folder and every -v source."
  done < <(box_mount_sources)
  paths_overlap "$(phys_path "${HOME}/.shellbox")" "$d" && iron_fail "$d must not be in or around ~/.shellbox (boxwall's console mounts it)."
  paths_overlap "$(phys_path "${IRON_STATE_DIR}")" "$d" && iron_fail "$d must not be in or around ${IRON_STATE_DIR}."

  IRON_HOSTS=()
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%#*}"; line="$(printf '%s' "$line" | tr -d ' \r' | tr '[:upper:]' '[:lower:]')"
    [[ -n "$line" ]] || continue
    [[ "$line" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ && "${line##*.}" =~ [a-z] ]] \
      || iron_fail "hosts: '$line' is not a plain host name (no wildcards, no addresses)."
    IRON_HOSTS+=( "$line" )
  done < "$d/hosts"
  (( ${#IRON_HOSTS[@]} )) || iron_fail "$d/hosts lists no host."
  (( ${#IRON_HOSTS[@]} <= 16 )) || iron_fail "$d/hosts lists more than 16 hosts."

  rulehosts="$(iron_check_yaml "$d/proxy.yaml")" || iron_fail "$d/proxy.yaml has more than allowlist and secrets rules (see above)."
  IRON_PLACEHOLDER_ENV=()
  for m in "${IRON_PLACEHOLDER_MAP[@]}"; do
    grep -qxF -- "${m%%=*}" <<<"${rulehosts}" && IRON_PLACEHOLDER_ENV+=( "${m#*=}" )
  done
  iron_has_secret "${IRON_PLACEHOLDER}" && iron_fail "a secret in $d/secrets matches shellbox's placeholder; use the real key."

  # No variable named after a secret goes into the box, and no -e carries a key.
  for e in ${ENV_VARS[@]+"${ENV_VARS[@]}"}; do
    [[ -n "$e" ]] || continue
    n="${e%%=*}"
    for h in ${IRON_PLACEHOLDER_ENV[@]+"${IRON_PLACEHOLDER_ENV[@]}"}; do
      [[ "$n" == "$h" ]] && iron_fail "-e $n: proxy.yaml adds the key for this variable's API, so shellbox sets $n to a placeholder in the box."
    done
    for h in "${IRON_BLOCK_ENV[@]}"; do
      [[ "$n" == "$h" ]] && iron_fail "-e $n would give the box a variable named after a secret in $d/secrets."
    done
    if [[ "$e" == *=* ]]; then v="${e#*=}"
    elif [[ "$n" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then v="${!n:-}"
    else v=""; fi
    iron_has_secret "$v" && iron_fail "the value of -e $n contains a secret from $d/secrets."
  done
  local kept=()
  for n in "${PI_FORWARD_ENV[@]}"; do
    for h in ${IRON_PLACEHOLDER_ENV[@]+"${IRON_PLACEHOLDER_ENV[@]}"}; do
      [[ "$n" == "$h" ]] || continue
      [[ -n "${!n:-}" ]] && echo "[shellbox:iron] not passing \$$n from the host: the box gets a placeholder and iron-proxy adds the real key." >&2
      continue 2
    done
    for h in "${IRON_BLOCK_ENV[@]}"; do [[ "$n" == "$h" ]] && continue 2; done
    kept+=( "$n" )
    iron_has_secret "${!n:-}" && iron_fail "\$$n on the host contains a secret from $d/secrets; unset it."
  done
  PI_FORWARD_ENV=( ${kept[@]+"${kept[@]}"} )
}

# True if the sidecar $1 belongs to a shellbox session that is gone (Security cond. 8).
iron_leftover() {
  local pid box host
  pid="$(docker container inspect -f '{{index .Config.Labels "shellbox.iron.pid"}}' "$1" 2>/dev/null)" || return 1
  host="$(docker container inspect -f '{{index .Config.Labels "shellbox.iron.host"}}' "$1" 2>/dev/null)" || return 1
  box="$(docker container inspect -f '{{index .Config.Labels "shellbox.iron.box"}}' "$1" 2>/dev/null)" || return 1
  [[ "$pid" =~ ^[0-9]+$ && "$host" == "$(uname -n)" ]] || return 1
  ps -p "$pid" >/dev/null 2>&1 && return 1
  if [[ -n "$box" && "$(docker container inspect -f '{{.State.Running}}' "$box" 2>/dev/null)" == true ]]; then
    return 1
  fi
  return 0
}

# Remove sidecars and networks left by a killed session (runs on every start).
iron_reap() {
  local c n pid host
  for c in $(docker ps -aq --filter label=shellbox.role=iron-proxy 2>/dev/null); do
    if iron_leftover "$c"; then
      echo "[shellbox:iron] removing an iron-proxy sidecar left by an ended session ($c)." >&2
      docker rm -f "$c" >/dev/null 2>&1 || true
    fi
  done
  for n in $(docker network ls -q --filter label=shellbox.role=iron-proxy 2>/dev/null); do
    pid="$(docker network inspect -f '{{index .Labels "shellbox.iron.pid"}}' "$n" 2>/dev/null || true)"
    host="$(docker network inspect -f '{{index .Labels "shellbox.iron.host"}}' "$n" 2>/dev/null || true)"
    [[ "$pid" =~ ^[0-9]+$ && "$host" == "$(uname -n)" ]] || continue
    ps -p "$pid" >/dev/null 2>&1 && continue
    docker network rm "$n" >/dev/null 2>&1 || true
  done
}

# Refuse if the key's bytes are in the agent config copied into the box (cond. 9).
iron_check_copied_config() {
  local t f
  for t in "${CLAUDE_CONFIG_TAR}" "${PI_CONFIG_TAR}"; do
    [[ -n "$t" && -f "$t" ]] || continue
    for f in "${IRON_SECRETS[@]}"; do
      if { tar -xOf "$t" 2>/dev/null || true; } | grep -aF -e "$(iron_secret_value "$f")" >/dev/null; then
        iron_fail "the agent config copied into the box contains secrets/${f##*/}; remove it from there."
      fi
    done
  done
}

# Session CA, made here with openssl (cond. 3): ECDSA P-256, 7 days, CA:TRUE with
# pathlen:0, and critical name constraints that permit only the listed hosts and
# exclude every IP address, so a certificate it signs for any other site fails.
iron_make_ca() {
  local d="$1" nc="" h
  for h in "${IRON_HOSTS[@]}"; do nc+="permitted;DNS:${h}, "; done
  nc+="excluded;IP:0.0.0.0/0.0.0.0, excluded;IP:0:0:0:0:0:0:0:0/0:0:0:0:0:0:0:0"
  ( umask 077
    openssl ecparam -name prime256v1 -genkey -noout -out "$d/ca.key" ) || iron_fail "openssl could not make the CA key."
  # The config goes in through a pipe, so there is no file to delete afterwards.
  openssl req -new -x509 -key "$d/ca.key" -days 7 -sha256 -set_serial "0x$(openssl rand -hex 8)" \
    -config <(printf '%s\n' '[req]' 'distinguished_name = dn' 'prompt = no' 'x509_extensions = v3_ca' \
      '[dn]' 'CN = shellbox iron-proxy session CA' \
      '[v3_ca]' 'basicConstraints = critical, CA:TRUE, pathlen:0' \
      'keyUsage = critical, keyCertSign, cRLSign' 'subjectKeyIdentifier = hash' \
      "nameConstraints = critical, ${nc}") \
    -out "$d/ca.crt" >/dev/null || iron_fail "openssl could not make the CA certificate."
}

# Deletes $1 only if it is a session folder (or a file in one) under the state
# folder; a symlink is removed itself, never followed. Returns 1 and deletes nothing
# for any other path, including when IRON_STATE_DIR is empty or unexpected.
iron_rm_state() {
  local p="${1:-}" base="${IRON_STATE_DIR:-}"
  if [[ -z "$p" || "$base" != /?*/.local/state/shellbox-iron-proxy || -L "$base" || -L "$base/sessions" ]]; then
    echo "Warning: --iron-proxy: not deleting '${p}': unexpected state folder '${base}'." >&2; return 1
  fi
  case "$p" in
    *..*|*/./*|*//*) echo "Warning: --iron-proxy: not deleting '${p}'." >&2; return 1 ;;
    "${base}/sessions/session-"[0-9]*) ;;
    *) echo "Warning: --iron-proxy: not deleting '${p}': not a session folder under ${base}." >&2; return 1 ;;
  esac
  if [[ -L "$p" || -f "$p" ]]; then rm -f -- "${p:?}"
  elif [[ -d "$p" ]]; then rm -rf -- "${p:?}"
  fi
  return 0
}

# Deletes the image build's scratch folder, and only a folder mktemp made under /tmp.
iron_rm_build_tmp() {
  if [[ "${1:-}" == /tmp/shellbox-iron-build.?????? && -d "$1" && ! -L "$1" ]]; then
    rm -rf -- "${1:?}"
  fi
  return 0
}

# Build the sidecar image (once per pinned version): download the release archive on
# the host, check its pinned SHA-256, and copy the static binary into an empty image.
# FROM scratch: no base image to pin, no ENV, nothing but the binary.
iron_build_image() {
  local arch want have tmp url
  have="$(docker image inspect "${IRON_IMAGE}" --format '{{ index .Config.Labels "shellbox.iron_proxy_sha256" }}' 2>/dev/null || true)"
  case "$(docker info --format '{{.Architecture}}' 2>/dev/null)" in
    x86_64|amd64) arch=amd64; want="${IRON_SHA256_AMD64}" ;;
    aarch64|arm64) arch=arm64; want="${IRON_SHA256_ARM64}" ;;
    *) iron_fail "no pinned iron-proxy build for this Docker architecture." ;;
  esac
  [[ "${REBUILD}" -eq 0 && "$have" == "$want" ]] && return 0
  url="https://github.com/paradigmxyz/iron-proxy/releases/download/v${IRON_VERSION}/iron-proxy_${IRON_VERSION}_linux_${arch}.tar.gz"
  if [[ "${SHELLBOX_DRY_RUN}" == 1 ]]; then
    printf '+ curl %q (expect sha256 %s)\n' "$url" "$want" >> "${SHELLBOX_DRY_RUN_LOG:-/dev/stderr}"
  else
    tmp="$(mktemp -d /tmp/shellbox-iron-build.XXXXXX)" || iron_fail "could not make a build folder under /tmp."
    [[ "$tmp" == /tmp/shellbox-iron-build.?????? && -d "$tmp" && ! -L "$tmp" ]] \
      || iron_fail "could not make a build folder under /tmp."
    mkdir "$tmp/ctx"
    if ! curl -fsSL --proto '=https' --tlsv1.2 --retry 2 -o "$tmp/iron-proxy.tar.gz" "$url"; then
      iron_rm_build_tmp "$tmp"; iron_fail "download failed: $url"
    fi
    if [[ "$(sha256_file "$tmp/iron-proxy.tar.gz")" != "$want" ]]; then
      iron_rm_build_tmp "$tmp"; iron_fail "the downloaded archive does not match the pinned SHA-256; not using it."
    fi
    tar -xzf "$tmp/iron-proxy.tar.gz" -C "$tmp/ctx" iron-proxy || { iron_rm_build_tmp "$tmp"; iron_fail "the archive has no iron-proxy binary."; }
    chmod 755 "$tmp/ctx/iron-proxy"
  fi
  # No base image (so none to pin by digest) and no ENV (cond. 5, 14).
  printf '%s\n' 'FROM scratch' 'COPY iron-proxy /iron-proxy' 'USER 65534:65534' 'ENTRYPOINT ["/iron-proxy"]' \
    > "${tmp:-${DRY_STATE}}/Dockerfile.iron"
  if [[ "${SHELLBOX_DRY_RUN}" == 1 && -n "${SHELLBOX_DRY_RUN_OUT:-}" ]]; then
    cp "${DRY_STATE}/Dockerfile.iron" "${SHELLBOX_DRY_RUN_OUT}/"
  fi
  docker build --label "shellbox.iron_proxy_sha256=${want}" -t "${IRON_IMAGE}" \
    -f "${tmp:-${DRY_STATE}}/Dockerfile.iron" "${tmp:-${DRY_STATE}}/ctx"
  [[ -n "${tmp:-}" ]] && iron_rm_build_tmp "$tmp"
  return 0
}

# Start the sidecar, check it, and set IRON_BOX_ARGS for the box.
iron_start() {
  local sc bx stamp d pid netspec https_listen ip h ok=0 want got
  iron_check_copied_config
  iron_build_image

  [[ "${IRON_STATE_DIR}" == /?*/.local/state/shellbox-iron-proxy ]] \
    || iron_fail "unexpected state folder '${IRON_STATE_DIR}' (is HOME set?)."
  ( umask 077; mkdir -p "${IRON_STATE_DIR}/sessions" "${IRON_STATE_DIR}/logs" )
  for d in "${IRON_STATE_DIR}" "${IRON_STATE_DIR}/sessions" "${IRON_STATE_DIR}/logs"; do
    [[ -d "$d" && ! -L "$d" && "$(file_uid "$d")" == "${HOST_UID}" ]] \
      || iron_fail "$d must be a folder owned by you (not a symlink)."
  done
  chmod 700 "${IRON_STATE_DIR}" "${IRON_STATE_DIR}/sessions" "${IRON_STATE_DIR}/logs"
  for d in "${IRON_STATE_DIR}"/sessions/session-*; do          # stale sessions (cond. 2)
    [[ -e "$d" || -L "$d" ]] || continue
    pid="${d##*/session-}"; pid="${pid%%-*}"
    [[ ! -L "$d" && "$pid" =~ ^[0-9]+$ ]] && ps -p "$pid" >/dev/null 2>&1 && continue
    iron_rm_state "$d" || iron_fail "could not clear the stale session folder $d."
  done
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  IRON_SESSION="${IRON_STATE_DIR}/sessions/session-$$-${stamp}"
  sc="${IRON_SESSION}/sidecar"; bx="${IRON_SESSION}/box"
  ( umask 077; mkdir -p "$sc/secrets" "$bx"
    for f in "${IRON_SECRETS[@]}"; do iron_secret_value "$f" > "$sc/secrets/${f##*/}"; done )
  IRON_LOG="${IRON_STATE_DIR}/logs/session-${stamp}-${CONTAINER_NAME}.jsonl"
  ( umask 077; : > "${IRON_LOG}" ); chmod 600 "${IRON_LOG}"

  # Public CAs the sidecar trusts upstream (cond. 11) and the box keeps trusting.
  docker run --rm --network none --entrypoint cat "${IMAGE_NAME}" /etc/ssl/certs/ca-certificates.crt \
    > "$sc/public-ca.pem" || iron_fail "could not read the CA bundle from ${IMAGE_NAME}."
  grep -q 'BEGIN CERTIFICATE' "$sc/public-ca.pem" || iron_fail "${IMAGE_NAME} has no CA bundle."
  iron_make_ca "$sc"
  cp "$sc/ca.crt" "$bx/ca.crt"
  cat "$sc/public-ca.pem" "$sc/ca.crt" > "$bx/ca-bundle.pem"
  chmod 755 "$bx"; chmod 644 "$bx/ca.crt" "$bx/ca-bundle.pem"

  if [[ "${USE_BOXWALL}" -eq 1 ]]; then
    # The box shares boxwall's namespace, where Docker refuses --add-host: give it
    # boxwall's own hosts file plus the listed names on loopback, read-only (cond. 12).
    # Each name gets an IPv4 and an IPv6 line, both 127.0.0.1 (the IPv6 one as
    # ::ffff:127.0.0.1): with an IPv4 line only, a lookup for IPv6 (AAAA) skips the
    # file and asks DNS, which answers with the real server's address.
    docker exec "${BOXWALL_NAME}" cat /etc/hosts > "${IRON_SESSION}/hosts.boxwall" \
      || iron_fail "could not read /etc/hosts of boxwall '${BOXWALL_NAME}'."
    awk -v names="${IRON_HOSTS[*]}" '
      BEGIN { n = split(names, a, " "); for (i = 1; i <= n; i++) drop[a[i]] = 1 }
      /^[ \t]*(#|$)/ { print; next }
      { out = $1; k = 0
        for (i = 2; i <= NF; i++) { if ($i ~ /^#/) break; if (!(tolower($i) in drop)) { out = out "\t" $i; k++ } }
        if (k) print out }' "${IRON_SESSION}/hosts.boxwall" > "${IRON_SESSION}/hosts"
    for h in "${IRON_HOSTS[@]}"; do printf '127.0.0.1\t%s\n::ffff:127.0.0.1\t%s\n' "$h" "$h" >> "${IRON_SESSION}/hosts"; done
    chmod 644 "${IRON_SESSION}/hosts"
    iron_rm_state "${IRON_SESSION}/hosts.boxwall" || iron_fail "could not clear ${IRON_SESSION}/hosts.boxwall."
    netspec="container:${BOXWALL_NAME}"
    https_listen="127.0.0.1:443"
  else
    # IPv4 only, even where the Docker daemon makes new networks IPv6 by default: the
    # box gets no IPv6 route out of this network.
    docker network create --ipv6=false --label shellbox.role=iron-proxy --label "shellbox.iron.pid=$$" \
      --label "shellbox.iron.host=$(uname -n)" "${IRON_NAME}" >/dev/null \
      || iron_fail "could not create the Docker network ${IRON_NAME}."
    IRON_NET_CREATED=1
    netspec="${IRON_NAME}"
    https_listen="0.0.0.0:443"     # the box reaches it over the per-box network
  fi

  # The sidecar: host user, no capabilities, read-only, a fixed environment (cond. 4, 5, 7).
  local iron_env=(
    "IRON_PROXY_HTTPS_LISTEN=${https_listen}"
    "IRON_PROXY_HTTP_LISTEN=127.0.0.1:80"
    "IRON_METRICS_LISTEN=${IRON_METRICS_LISTEN}"
    "IRON_DNS_ENABLED=false"
    "IRON_TLS_MODE=mitm"
    "IRON_TLS_CA_CERT=/run/iron-proxy/ca.crt"
    "IRON_TLS_CA_KEY=/run/iron-proxy/ca.key"
    "IRON_LOG_LEVEL=info"
    "IRON_PROXY_UPSTREAM_DENY_CIDRS=${IRON_DENY_CIDRS}"
  )
  local run=( run -d --rm --name "${IRON_NAME}"
    --label shellbox.role=iron-proxy --label "shellbox.iron.pid=$$"
    --label "shellbox.iron.box=${CONTAINER_NAME}" --label "shellbox.iron.host=$(uname -n)"
    --user "${HOST_UID}:${HOST_GID}" --cap-drop ALL --security-opt no-new-privileges:true
    --read-only --pids-limit 64 --memory 256m --network "${netspec}"
    -v "${IRON_DIR}/proxy.yaml:/run/iron-proxy/proxy.yaml:ro"
    -v "$sc/secrets:/run/iron-proxy/secrets:ro"
    -v "$sc/ca.crt:/run/iron-proxy/ca.crt:ro"
    -v "$sc/ca.key:/run/iron-proxy/ca.key:ro"
    -v "$sc/public-ca.pem:/etc/ssl/certs/ca-certificates.crt:ro" )
  for h in "${iron_env[@]}"; do run+=( -e "$h" ); done
  docker "${run[@]}" "${IRON_IMAGE}" -config /run/iron-proxy/proxy.yaml >/dev/null \
    || iron_fail "the iron-proxy sidecar did not start."
  IRON_STARTED=1
  ( exec docker logs -f "${IRON_NAME}" >> "${IRON_LOG}" 2>&1 ) &

  # What Docker actually started: no added variable (a Docker CLI proxy setting would
  # add some), the host user, no added capability.
  want="$(for h in "${iron_env[@]}"; do printf '%s\n' "${h%%=*}"; done | LC_ALL=C sort)"
  got="$(docker container inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "${IRON_NAME}" \
         | sed -e 's/=.*//' -e '/^$/d' -e '/^PATH$/d' | LC_ALL=C sort)"
  [[ "$got" == "$want" ]] || iron_fail "the sidecar's environment is not the fixed list (Docker added: $(LC_ALL=C comm -13 <(printf '%s\n' "$want") <(printf '%s\n' "$got") | tr '\n' ' ')). Remove proxy settings from ~/.docker/config.json."
  [[ "$(docker container inspect -f '{{.Config.User}}' "${IRON_NAME}")" == "${HOST_UID}:${HOST_GID}" && "${HOST_UID}" != 0 ]] \
    || iron_fail "the sidecar is not running as your (non-root) user."
  [[ "$(docker container inspect -f '{{len .HostConfig.CapAdd}}' "${IRON_NAME}")" == 0 ]] \
    || iron_fail "the sidecar has an added capability."

  # Ready when it answers TLS on 443 with a certificate from this session's CA.
  local probe_net="container:${IRON_NAME}"
  [[ "${USE_BOXWALL}" -eq 1 ]] && probe_net="container:${BOXWALL_NAME}"
  for _ in $(seq 1 30); do
    if docker run --rm --network "${probe_net}" --user "${HOST_UID}:${HOST_GID}" --cap-drop ALL \
         --security-opt no-new-privileges:true -v "$bx:/run/shellbox-iron-proxy:ro" --entrypoint curl \
         "${IMAGE_NAME}" -sS -o /dev/null --max-time 3 --cacert /run/shellbox-iron-proxy/ca.crt \
         --resolve "${IRON_HOSTS[0]}:443:127.0.0.1" "https://${IRON_HOSTS[0]}/" >/dev/null 2>&1; then
      ok=1; break
    fi
    sleep 0.5
  done
  if [[ "$ok" -ne 1 ]]; then
    echo "Error: --iron-proxy: the sidecar did not answer on port 443 with this session's CA. Its log:" >&2
    sed 's/^/  /' "${IRON_LOG}" >&2 || true
    exit 2
  fi

  IRON_BOX_ARGS=( -v "$bx:/run/shellbox-iron-proxy:ro"
    -e "NODE_EXTRA_CA_CERTS=/run/shellbox-iron-proxy/ca.crt"
    -e "SSL_CERT_FILE=/run/shellbox-iron-proxy/ca-bundle.pem"
    -e "REQUESTS_CA_BUNDLE=/run/shellbox-iron-proxy/ca-bundle.pem"
    -e "CURL_CA_BUNDLE=/run/shellbox-iron-proxy/ca-bundle.pem" )
  for h in ${IRON_PLACEHOLDER_ENV[@]+"${IRON_PLACEHOLDER_ENV[@]}"}; do
    IRON_BOX_ARGS+=( -e "${h}=${IRON_PLACEHOLDER}" )      # a fake value, not the key (cond. 9)
  done
  if [[ "${USE_BOXWALL}" -eq 1 ]]; then
    IRON_BOX_ARGS+=( -v "${IRON_SESSION}/hosts:/etc/hosts:ro" )
  else
    ip="$(docker container inspect -f "{{(index .NetworkSettings.Networks \"${IRON_NAME}\").IPAddress}}" "${IRON_NAME}")"
    [[ "$ip" =~ ^[0-9.]+$ ]] || iron_fail "could not read the sidecar's address."
    IRON_BOX_ARGS+=( --network "${IRON_NAME}" )
    # Each name maps to the sidecar for both address families (cond. 12): the IPv4
    # address, and the same address as IPv6 (::ffff:IP, which connects over IPv4 to
    # the sidecar). With the IPv4 entry alone, an IPv6 (AAAA) lookup skips /etc/hosts
    # and DNS answers with the real server's IPv6 address.
    for h in "${IRON_HOSTS[@]}"; do IRON_BOX_ARGS+=( --add-host "${h}:${ip}" --add-host "${h}:::ffff:${ip}" ); done
  fi

  if [[ "${SHELLBOX_DRY_RUN}" == 1 && -n "${SHELLBOX_DRY_RUN_OUT:-}" ]]; then
    # Dry run only (no container ever trusts this CA): keep copies for the tests.
    cp "$sc/ca.crt" "$sc/ca.key" "$sc/public-ca.pem" "$bx/ca-bundle.pem" "${SHELLBOX_DRY_RUN_OUT}/"
    [[ -f "${IRON_SESSION}/hosts" ]] && cp "${IRON_SESSION}/hosts" "${SHELLBOX_DRY_RUN_OUT}/"
    printf '%s\n' "${IRON_SESSION}" > "${SHELLBOX_DRY_RUN_OUT}/session-path"
    printf '%s\n' "${IRON_LOG}" > "${SHELLBOX_DRY_RUN_OUT}/log-path"
  fi

  printf '\033[1;36m[shellbox:iron]\033[0m iron-proxy %s sidecar %s adds the key for: %s\n' \
    "${IRON_VERSION}" "${IRON_NAME}" "${IRON_HOSTS[*]}" >&2
  printf '  the key stays outside the box; log: %s\n' "${IRON_LOG}" >&2
}

# Stop the sidecar and remove the network and the session folder (CA key included).
# shellcheck disable=SC2329  # called from the EXIT trap
iron_stop() {
  if [[ "${IRON_STARTED}" -eq 1 ]]; then
    docker stop -t 3 "${IRON_NAME}" >/dev/null 2>&1 || true
    docker rm -f "${IRON_NAME}" >/dev/null 2>&1 || true
  fi
  if [[ "${IRON_NET_CREATED}" -eq 1 ]]; then
    docker network rm "${IRON_NAME}" >/dev/null 2>&1 || true
  fi
  if [[ -n "${IRON_SESSION}" ]] && [[ -e "${IRON_SESSION}" || -L "${IRON_SESSION}" ]]; then
    iron_rm_state "${IRON_SESSION}" || true
  fi
  return 0
}

# Parse args
while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|--profile)
      [[ $# -ge 2 ]] || { echo "Missing argument for $1" >&2; exit 2; }
      PROFILE="$2"
      shift 2
      ;;
    -v|--volume)
      [[ $# -ge 2 ]] || { echo "Missing argument for $1" >&2; exit 2; }
      EXTRA_MOUNTS+=("$2")
      shift 2
      ;;
    -e|--env)
      [[ $# -ge 2 ]] || { echo "Missing argument for $1" >&2; exit 2; }
      ENV_VARS+=("$2")
      shift 2
      ;;
    -p|--port)
      [[ $# -ge 2 ]] || { echo "Missing argument for $1" >&2; exit 2; }
      PORTS+=("$2")
      shift 2
      ;;
    -N|--network)
      [[ $# -ge 2 ]] || { echo "Missing argument for $1" >&2; exit 2; }
      NETWORKS+=("$2")
      shift 2
      ;;
    --container-name)
      [[ $# -ge 2 ]] || { echo "Missing argument for $1" >&2; exit 2; }
      CONTAINER_NAME="$2"
      shift 2
      ;;
    --image)
      [[ $# -ge 2 ]] || { echo "Missing argument for $1" >&2; exit 2; }
      IMAGE_NAME="$2"
      CUSTOM_IMAGE=1
      shift 2
      ;;
    --rebuild)
      REBUILD=1
      shift
      ;;
    --no-build)
      NO_BUILD=1
      shift
      ;;
    --runsc)
      USE_RUNSC=1
      shift
      ;;
    --boxwall|--boxwall-name)
      [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || {
        echo "Error: $1 needs the boxwall's NAME, e.g. $1 proj-a (start it with ./boxwall/boxwall.sh --name proj-a)." >&2
        exit 2; }
      BOXWALL_NAME="$2"
      USE_BOXWALL=1
      shift 2
      ;;
    --allow-install)
      ALLOW_INSTALL=1
      shift
      ;;
    --agent)
      [[ $# -ge 2 ]] || { echo "Missing argument for $1 (expected one of: ${SUPPORTED_AGENTS})" >&2; exit 2; }
      AGENT="$2"
      case " ${SUPPORTED_AGENTS} " in
        *" ${AGENT} "*) ;;
        *) echo "Error: unknown --agent '${AGENT}'. Supported: ${SUPPORTED_AGENTS}." >&2; exit 2 ;;
      esac
      shift 2
      ;;
    --boxwatch|--boxwatch-name)
      [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || {
        echo "Error: $1 needs the boxwatch's NAME, e.g. $1 proj-a (start it with ./boxwatch/boxwatch.sh --name proj-a)." >&2
        exit 2; }
      BOXWATCH_NAME="$2"
      USE_BOXWATCH=1
      shift 2
      ;;
    --allow-local-host)
      ALLOW_LOCAL_HOST=1
      shift
      ;;
    --iron-proxy=*)
      IRON_DIR="${1#--iron-proxy=}"
      [[ -n "${IRON_DIR}" ]] || {
        echo "Error: --iron-proxy= needs a folder; use --iron-proxy alone for ${IRON_DEFAULT_DIR}." >&2
        exit 2; }
      IRON_DIR_DEFAULTED=0
      shift
      ;;
    --iron-proxy)
      # The folder is optional. The next word is taken as DIR only if it is an
      # existing folder and not an option; anything else is left for the next round
      # (an option, --, or the box's command). A word that looks like a path but
      # does not exist is refused, so a mistyped DIR never falls back to the default.
      if [[ $# -ge 2 && -n "$2" && "$2" != -* && -d "$2" ]]; then
        IRON_DIR="$2"; IRON_DIR_DEFAULTED=0
        shift 2
      elif [[ $# -ge 2 && "$2" != -* && "$2" == */* && ! -e "$2" ]]; then
        echo "Error: --iron-proxy: '$2' is not a folder. To run a command in the box, put it after --." >&2
        exit 2
      else
        IRON_DIR="${IRON_DEFAULT_DIR}"; IRON_DIR_DEFAULTED=1
        shift
      fi
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      break
      ;;
    -*)
      echo "Unknown option: $1 (see --help)" >&2
      exit 2
      ;;
    *)
      break
      ;;
  esac
done

# Catch conflicting flags
if [[ "${NO_BUILD}" -eq 1 && "${REBUILD}" -eq 1 ]]; then
  echo "Error: --no-build and --rebuild are mutually exclusive" >&2
  exit 2
fi

# --boxwatch records via host-kernel eBPF, which can't see syscalls a gVisor sandbox
# makes (they're serviced by the runsc sentry in userspace), so the watcher would
# go blind. Refuse the combination rather than record nothing.
if [[ "${USE_BOXWATCH}" -eq 1 && "${USE_RUNSC}" -eq 1 ]]; then
  echo "Error: --boxwatch (host eBPF) can't observe syscalls under gVisor; --boxwatch and --runsc are mutually exclusive." >&2
  exit 2
fi

# Host-egress block (default ON): keep a rogue agent inside the box from reaching
# services bound to the host (host.docker.internal & the Docker Desktop host range).
# Implemented by a transient NET_ADMIN helper that injects iptables DROP rules into
# the box's netns after start; the box keeps --cap-drop ALL so it can't undo them.
# Disabled when:
#   --allow-local-host : the operator explicitly wants host access.
#   --boxwall    : boxwall already default-denies ALL egress (host included).
#   --runsc      : gVisor runs its own userspace netstack, which sends packets past
#                  iptables, so neither this block nor boxwall can gate it.
LOCKDOWN=1
if [[ "${ALLOW_LOCAL_HOST}" -eq 1 ]]; then
  LOCKDOWN=0
elif [[ "${USE_BOXWALL}" -eq 1 ]]; then
  LOCKDOWN=0
elif [[ "${USE_RUNSC}" -eq 1 ]]; then
  echo "Warning: the host-egress block can't be applied under gVisor (--runsc): its network stack bypasses iptables. Pass --allow-local-host to silence this." >&2
  LOCKDOWN=0
fi

# Compute image name default after args:
# - If --image not provided, use IMAGE_REPO:PROFILE
# - claude (the default agent) keeps the lean ":PROFILE" tag; pi appends "-pi" so
#   it's a distinct, separately-cached image.
if [[ -z "${IMAGE_NAME}" ]]; then
  _agent_tag=""
  [[ "${AGENT}" != "claude" ]] && _agent_tag="-${AGENT}"
  IMAGE_NAME="${IMAGE_REPO}:${PROFILE}${_agent_tag}"
fi

# --boxwatch needs a deterministic container name so the out-of-box watcher can map
# this sandbox to its cgroup. Give it one if the user didn't (PID keeps it unique
# across concurrent watched sandboxes).
if [[ "${USE_BOXWATCH}" -eq 1 && -z "${CONTAINER_NAME}" ]]; then
  CONTAINER_NAME="shellbox-watched-$$"
fi

# The host-egress block helper must address this box by a stable name to join its
# netns, so give it one if the user didn't (PID keeps it unique across concurrent boxes).
if [[ "${LOCKDOWN}" -eq 1 && -z "${CONTAINER_NAME}" ]]; then
  CONTAINER_NAME="shellbox-$$"
fi
# --iron-proxy labels its sidecar with the box's name, to tell a live session from a
# killed one.
if [[ -n "${IRON_DIR}" && -z "${CONTAINER_NAME}" ]]; then
  CONTAINER_NAME="shellbox-$$"
fi

PWD_ABS="$(pwd)"

# Sanity checks, all before the (possibly slow) build.
# Never bind-mount your whole home dir (~/.ssh, ~/.aws, ...) or / into the box.
if [[ "${HOME%/}/" == "${PWD_ABS%/}/"* ]]; then
  echo "Error: refusing to mount ${PWD_ABS} into the box (it would expose ~/.ssh, ~/.aws, ...); cd into a project dir." >&2
  exit 2
fi
# Nor the --iron-proxy key folder's default place or its session folder, with or
# without the flag: the box runs as your user and could read the key there.
while IFS= read -r _src; do
  for _keep in "${IRON_DEFAULT_DIR}" "${IRON_HOME_DEFAULT_DIR}" "${IRON_STATE_DIR}"; do
    if paths_overlap "${_src}" "$(phys_path "${_keep}")"; then
      echo "Error: refusing to mount ${_src:-an unresolved -v source} into the box: it overlaps ${_keep}, where --iron-proxy keeps keys or its CA." >&2
      exit 2
    fi
  done
done < <(box_mount_sources)
if (( ${#NETWORKS[@]} )); then
  for _net in "${NETWORKS[@]}"; do
    case "${_net}" in shellbox-iron-*|container:*-iron|container:shellbox-iron-*)
      echo "Error: -N ${_net}: an iron-proxy sidecar serves only the box it was started for." >&2
      exit 2 ;;
    esac
  done
fi
if [[ -n "${IRON_DIR}" ]]; then
  if [[ "${CUSTOM_IMAGE}" -eq 1 ]]; then
    echo "Error: --iron-proxy needs shellbox's own image (it reads its CA bundle and uses its curl); drop --image." >&2
    exit 2
  fi
  if [[ "${IRON_DIR_DEFAULTED}" -eq 1 && ! -d "${IRON_DIR}" ]]; then
    {
      echo "Error: --iron-proxy without a folder uses ${IRON_DIR}, which does not exist."
      echo "Create it (mode 0700) with proxy.yaml, hosts and secrets/NAME (one key per file, mode 0600);"
      echo "iron-proxy/README.md in the shellbox repository has a template. Or pass --iron-proxy DIR."
    } >&2
    exit 2
  fi
  iron_validate "${IRON_DIR}"
  if [[ "${USE_BOXWALL}" -eq 1 ]]; then IRON_NAME="${BOXWALL_NAME}-iron"; else IRON_NAME="shellbox-iron-$$"; fi
fi
# --boxwall shares the boxwall's netns, so -p/-N can't apply; and gVisor's userspace
# network stack sends packets past boxwall's iptables rules, so it can't gate runsc.
if [[ "${USE_BOXWALL}" -eq 1 ]]; then
  if (( ${#PORTS[@]} )) || (( ${#NETWORKS[@]} )); then
    echo "Error: --boxwall shares the boxwall's network namespace, so -p/--port and -N/--network can't be used with it." >&2
    exit 2
  fi
  if [[ "${USE_RUNSC}" -eq 1 ]]; then
    echo "Error: --runsc can't be combined with --boxwall: gVisor's network stack bypasses boxwall's iptables rules." >&2
    exit 2
  fi
fi
# The host-egress helper joins the box's netns; with -N host or container:X that's
# another namespace, whose firewall it would rewrite (and never clean up).
if [[ "${LOCKDOWN}" -eq 1 ]] && (( ${#NETWORKS[@]} )); then
  for _net in "${NETWORKS[@]}"; do
    case "${_net}" in host|container:*)
      echo "Error: -N ${_net} shares another network namespace, so the host-egress block can't be applied safely; add --allow-local-host to run without it." >&2
      exit 2 ;;
    esac
  done
fi
if [[ "${LOCKDOWN}" -eq 1 && "${CUSTOM_IMAGE}" -eq 1 ]]; then
  echo "Warning: --image: the host-egress block is only fail-closed with shellbox's own entrypoint; another image may start before it's applied." >&2
fi
# The helpers find the box by name, so an existing container with that name would be
# the one they act on (and `docker run` would fail anyway).
if [[ -n "${CONTAINER_NAME}" ]] && docker container inspect "${CONTAINER_NAME}" >/dev/null 2>&1; then
  echo "Error: a container named '${CONTAINER_NAME}' already exists; remove it or pick another --container-name." >&2
  exit 2
fi
# Both --boxwall and --boxwatch are fail-closed: each depends on a helper that must
# already be running in its own window. If any is down, print the command to start it.
_missing=()
# boxwall counts as running only with both its netns holder and its console up.
if [[ "${USE_BOXWALL}" -eq 1 ]] && ! { service_up "${BOXWALL_NAME}" boxwall shellbox-boxwall \
     && service_up "${BOXWALL_NAME}-ctl" boxwall-ctl shellbox-boxwall; }; then
  _missing+=( "boxwall '${BOXWALL_NAME}' is not running. Start it in another window with:"$'\n'"      ./boxwall/boxwall.sh --name ${BOXWALL_NAME}" )
fi
if [[ "${USE_BOXWATCH}" -eq 1 ]] && ! service_up "${BOXWATCH_NAME}-watch" boxwatch shellbox-boxwatch; then
  _missing+=( "boxwatch '${BOXWATCH_NAME}' is not running. Start it in another window with:"$'\n'"      ./boxwatch/boxwatch.sh --name ${BOXWATCH_NAME}" )
fi
if (( ${#_missing[@]} )); then
  echo "Error: required service(s) not running:" >&2
  for _m in "${_missing[@]}"; do
    printf '  - %s\n' "${_m}" >&2
  done
  exit 2
fi
# iron-proxy: one box per sidecar. Clear sidecars left by killed sessions, then
# refuse to join a boxwall that already has one (its key would serve this box too),
# and refuse to give a boxwall a sidecar while another box shares its namespace.
iron_reap
if [[ "${USE_BOXWALL}" -eq 1 ]] && docker container inspect "${BOXWALL_NAME}-iron" >/dev/null 2>&1; then
  echo "Error: boxwall '${BOXWALL_NAME}' has an iron-proxy sidecar (${BOXWALL_NAME}-iron) serving another box; only that box may use it." >&2
  echo "  If that session is gone, remove it with: docker rm -f ${BOXWALL_NAME}-iron" >&2
  exit 2
fi
if [[ -n "${IRON_DIR}" && "${USE_BOXWALL}" -eq 1 ]]; then
  _bw_id="$(docker container inspect -f '{{.Id}}' "${BOXWALL_NAME}" 2>/dev/null || true)"
  for _c in $(docker ps -q 2>/dev/null); do
    read -r _cname _cmode < <(docker container inspect -f '{{.Name}} {{.HostConfig.NetworkMode}}' "${_c}" 2>/dev/null || true)
    [[ "${_cname}" == "/${BOXWALL_NAME}-ctl" ]] && continue
    if [[ "${_cmode}" == "container:${BOXWALL_NAME}" || ( -n "${_bw_id}" && "${_cmode}" == "container:${_bw_id}" ) ]]; then
      echo "Error: --iron-proxy: another box (${_cname#/}) already uses boxwall '${BOXWALL_NAME}'; it would reach the key too. Stop it first." >&2
      exit 2
    fi
  done
fi
# Each boxwatch keeps its logs and target registrations in its own dir.
WATCH_DIR="${HOME}/.shellbox/watch/${BOXWATCH_NAME}"
# The watcher's integrity rests on the box NOT being able to write to WATCH_DIR
# (where target registrations live), so it must sit outside the bind-mounted workdir.
if [[ "${USE_BOXWATCH}" -eq 1 ]]; then
  mkdir -p "${WATCH_DIR}/targets"   # must exist to resolve its real path
  _watch_abs="$(abs_host_path "${WATCH_DIR}")"
  case "${_watch_abs%/}/" in
    "${PWD_ABS%/}/"*)
      echo "Error: --boxwatch dir (${_watch_abs}) is inside the bind-mounted workdir (${PWD_ABS}); the box could tamper with its own watcher." >&2
      echo "Point boxwatch at a dir outside this tree (boxwatch.sh --watch-dir ...) or run shellbox from elsewhere." >&2
      exit 2 ;;
  esac
fi

# Cleanup handler for temp files (runs on EXIT now that we don't exec)
TMPDIR_BUILD=""
CLAUDE_CONFIG_TAR=""
CLAUDE_JSON_DIR=""
PI_CONFIG_TAR=""
WATCH_TARGET_FILE=""
LOCKDOWN_GATE_DIR=""
cleanup() {
  # The iron-proxy sidecar goes first: stopping it also ends its log follower.
  iron_stop
  # Stop any still-running background helper first, so none writes after cleanup.
  local live; live="$(jobs -p)"
  if [[ -n "${live}" ]]; then
    kill ${live} 2>/dev/null || true
    wait 2>/dev/null || true
  fi
  [[ -n "${TMPDIR_BUILD}" ]] && rm -rf "${TMPDIR_BUILD}"
  [[ -n "${CLAUDE_CONFIG_TAR}" && -f "${CLAUDE_CONFIG_TAR}" ]] && rm -f "${CLAUDE_CONFIG_TAR}"
  [[ -n "${CLAUDE_JSON_DIR}" && -d "${CLAUDE_JSON_DIR}" ]] && rm -rf "${CLAUDE_JSON_DIR}"
  [[ -n "${PI_CONFIG_TAR}" && -f "${PI_CONFIG_TAR}" ]] && rm -f "${PI_CONFIG_TAR}"
  # Deregister from the watcher so it stops scoping probes to a dead cgroup.
  [[ -n "${WATCH_TARGET_FILE}" && -f "${WATCH_TARGET_FILE}" ]] && rm -f "${WATCH_TARGET_FILE}"
  [[ -n "${LOCKDOWN_GATE_DIR}" && -d "${LOCKDOWN_GATE_DIR}" ]] && rm -rf "${LOCKDOWN_GATE_DIR}"
  dry_state_rm
  return 0   # a skipped check above must not replace the script's exit status
}
trap cleanup EXIT

# Build (cached by embedded Dockerfile hash + UID/GID) unless disabled
if [[ "${NO_BUILD}" -eq 0 ]]; then
  TMPDIR_BUILD="$(mktemp -d)"

  extract_dockerfile > "${TMPDIR_BUILD}/Dockerfile"
  if [[ ! -s "${TMPDIR_BUILD}/Dockerfile" ]]; then
    echo "Failed to extract embedded Dockerfile (marker missing?)" >&2
    exit 2
  fi

  DOCKERFILE_HASH="$(sha256_file "${TMPDIR_BUILD}/Dockerfile")"
  # Include UID/GID and the selected agent in the cache key so a different user
  # or a different --agent triggers a rebuild (the agent is a build-arg, so the
  # Dockerfile text alone doesn't capture it).
  CACHE_KEY="${DOCKERFILE_HASH}:${HOST_UID}:${HOST_GID}:agent=${AGENT}"

  existing_hash="$(
    docker image inspect "${IMAGE_NAME}" \
      --format '{{ index .Config.Labels "shellbox.dockerfile_sha256" }}' 2>/dev/null || true
  )"

  if [[ "${REBUILD}" -eq 1 ]] || [[ "${existing_hash}" != "${CACHE_KEY}" ]]; then
    docker build \
      $( (( REBUILD )) && echo "--no-cache --pull" ) \
      --build-arg HOST_UID="${HOST_UID}" \
      --build-arg HOST_GID="${HOST_GID}" \
      --build-arg AGENT="${AGENT}" \
      --label "shellbox.dockerfile_sha256=${CACHE_KEY}" \
      -t "${IMAGE_NAME}" \
      "${TMPDIR_BUILD}"
  fi
fi

# Prepare host Claude config for copy into container (MVP / surgical).
# Only for --agent claude: other agents don't install Claude, so they get none of it.
if [[ "${AGENT}" == "claude" ]]; then
  # Copy ONLY settings, auth, and user customizations — NOT history, caches,
  # projects, sessions, todos, statsig, or the (8MB+) plugins/marketplace dir.
  CLAUDE_CONFIG_INCLUDES=(
    ".claude/settings.json"        # global settings
    ".claude/.credentials.json"    # auth token (avoids re-login in the box)
    ".claude/CLAUDE.md"            # global memory / instructions
    ".claude/agents"              # custom subagents
    ".claude/commands"            # custom slash commands
    ".claude/skills"              # custom skills
    ".claude/output-styles"       # custom output styles
  )

  _tar_items=()
  for _item in "${CLAUDE_CONFIG_INCLUDES[@]}"; do
    [[ -e "${HOME}/${_item}" ]] && _tar_items+=("${_item}")
  done

  # Strip ~/.claude.json down to onboarding/auth keys so Claude doesn't re-run
  # onboarding on every start, while dropping per-project history and the pile of
  # cached telemetry (statsig/growthbook/tips/...). Needs python3 on the host; if
  # it's missing we just skip .claude.json (auth still works via .credentials.json).
  if [[ -f "${HOME}/.claude.json" ]] && command -v python3 >/dev/null 2>&1; then
    CLAUDE_JSON_DIR="$(mktemp -d)"
    if ! python3 - "${HOME}/.claude.json" "${CLAUDE_JSON_DIR}/.claude.json" <<'PY'
import json, sys
src, dst = sys.argv[1], sys.argv[2]
KEEP = {
    "hasCompletedOnboarding", "lastOnboardingVersion",
    "userID", "oauthAccount", "customApiKeyResponses",
    "installMethod", "autoUpdates", "firstStartTime",
    "lastReleaseNotesSeen",
}
try:
    d = json.load(open(src))
except Exception:
    d = {}
# Note: the "trust this folder" entry is injected at container startup by the
# entrypoint (see Dockerfile below), so it works even if the host lacks python3.
json.dump({k: d[k] for k in KEEP if k in d}, open(dst, "w"), indent=2)
PY
    then
      rm -rf "${CLAUDE_JSON_DIR}"; CLAUDE_JSON_DIR=""   # stripping failed; skip it
    fi
  fi

  # Build the tarball: allowlisted .claude items (rooted at $HOME) plus the
  # stripped .claude.json (rooted at its staging dir). Repeated -C is honored by
  # both GNU and BSD tar. Entrypoint unpacks this into $HOME on startup.
  if (( ${#_tar_items[@]} )) || [[ -n "${CLAUDE_JSON_DIR}" ]]; then
    CLAUDE_CONFIG_TAR="$(mktemp "/tmp/claude-config-XXXXXXXX")"
    _tar_args=( -cf "${CLAUDE_CONFIG_TAR}" )
    (( ${#_tar_items[@]} ))    && _tar_args+=( -C "${HOME}" "${_tar_items[@]}" )
    [[ -n "${CLAUDE_JSON_DIR}" ]] && _tar_args+=( -C "${CLAUDE_JSON_DIR}" ".claude.json" )
    # COPYFILE_DISABLE: stop macOS bsdtar adding AppleDouble ._* entries.
    if ! COPYFILE_DISABLE=1 tar "${_tar_args[@]}"; then
      echo "Warning: couldn't copy your Claude config into the box (see tar error above)." >&2
      rm -f "${CLAUDE_CONFIG_TAR}"; CLAUDE_CONFIG_TAR=""
    fi
  fi
fi

# Prepare host pi config (--agent pi only), same allowlist approach as Claude:
# settings, auth, models, and customizations — NOT sessions or pi's own install.
if [[ "${AGENT}" == "pi" ]]; then
  PI_HOST_DIR="${PI_CODING_AGENT_DIR:-${HOME}/.pi/agent}"
  PI_CONFIG_INCLUDES=(
    "settings.json" "auth.json" "models.json" "mcp.json" "keybindings.json"
    "AGENTS.md" "AGENTS.override.md" "CLAUDE.md" "SYSTEM.md" "APPEND_SYSTEM.md"
    "extensions" "skills" "prompts" "themes"
  )
  _pi_items=()
  for _item in "${PI_CONFIG_INCLUDES[@]}"; do
    [[ -e "${PI_HOST_DIR}/${_item}" ]] && _pi_items+=("${_item}")
  done
  if (( ${#_pi_items[@]} )); then
    PI_CONFIG_TAR="$(mktemp "/tmp/pi-config-XXXXXXXX")"
    if ! COPYFILE_DISABLE=1 tar -cf "${PI_CONFIG_TAR}" -C "${PI_HOST_DIR}" "${_pi_items[@]}"; then
      echo "Warning: couldn't copy your pi config into the box (see tar error above)." >&2
      rm -f "${PI_CONFIG_TAR}"; PI_CONFIG_TAR=""
    fi
  fi
fi

# --iron-proxy: start the sidecar before the box; cleanup() stops it with the box.
if [[ -n "${IRON_DIR}" ]]; then
  iron_start
fi

DOCKER_ARGS=(
  run --rm -i
  --user "${HOST_UID}:${HOST_GID}"
  -w "${WORKDIR}"
  -v "${PWD_ABS}:${WORKDIR}"

  # Env vars (incl. TERM, PIP_NO_CACHE_DIR, SHELLBOX_*, and any -e flags) are
  # added below from the ENV_VARS array. Only genuine run flags live here.
  --pids-limit "${PIDS_LIMIT}"
)
[[ -t 0 && -t 1 ]] && DOCKER_ARGS+=( -t )   # pipes and CI have no terminal

# Sandbox hardening posture.
#
# Strict (default): drop ALL Linux capabilities and forbid privilege escalation.
# Ideal for "just let Claude read and run my code" — but it also blocks system
# package installs, because sudo/apt can no longer elevate.
#
# --allow-install: loosen the *in-container* restrictions just enough that an
# autonomous agent can install software and do real work, WITHOUT handing it any
# new reach over the host. We keep Docker's DEFAULT capability set and DEFAULT
# seccomp profile — both designed to prevent container->host escape — and leave
# no-new-privileges off so `sudo apt-get install ...` works. The container's only
# persistent effect on the host
# stays exactly what it was: outbound network + writes to the bind-mounted
# workdir. We still run as your host UID, so files the agent creates in the
# workdir remain host-owned (sudo grants in-container root only when needed).
if [[ "${ALLOW_INSTALL}" -eq 1 ]]; then
  # No --cap-drop ALL and no no-new-privileges here, on purpose: that's what lets
  # the agent install software. Host isolation is preserved by NOT adding any of the
  # dangerous escapes (--privileged, docker socket, host mounts, --pid=host, ...).
  #
  # BUT we still strip the two network-admin caps from the default set:
  #   NET_RAW   - with it the box can open an AF_PACKET/SOCK_RAW socket and inject
  #               raw L2 frames straight to the wire. AF_PACKET TX goes
  #               dev_queue_xmit and NEVER traverses netfilter's LOCAL_OUT hook, so
  #               it sidesteps boxwall's entire iptables OUTPUT egress filter AND
  #               produces no connect() for boxwatch to see. boxwall's threat model
  #               (boxwall/README.md) assumes the box can't do this.
  #   NET_ADMIN - lets the box rewrite iptables / set SO_MARK (forge the proxy's
  #               fwmark exemption) in the shared netns. Not in Docker's default set
  #               today, dropped here belt-and-braces so a default change can't
  #               silently re-open it.
  # apt/sudo/dpkg need neither, so installs still work.
  DOCKER_ARGS+=(
    --cap-drop NET_RAW
    --cap-drop NET_ADMIN
  )
else
  # Light sandboxing (remove --cap-drop ALL if it breaks something you need)
  DOCKER_ARGS+=(
    --cap-drop ALL
    --security-opt no-new-privileges:true
  )
fi

# Opt-in gVisor: only add --runtime=runsc if the daemon actually has it
# registered; otherwise warn and fall back to the default runtime.
if [[ "${USE_RUNSC}" -eq 1 ]]; then
  if docker info --format '{{json .Runtimes}}' 2>/dev/null | grep -q '"runsc"'; then
    DOCKER_ARGS+=( --runtime=runsc )
  else
    echo "Warning: --runsc requested but the 'runsc' runtime is not registered with the Docker daemon; continuing without gVisor." >&2
  fi
fi

# Opt-in boxwall: share the boxwall container's network namespace so ALL egress is
# forced through its interactive proxy (see boxwall.sh). Checked running above.
if [[ "${USE_BOXWALL}" -eq 1 ]]; then
  DOCKER_ARGS+=( --network "container:${BOXWALL_NAME}" )
fi

# Host-egress block: the entrypoint blocks until a background helper (below) confirms
# the DROP rules are in place, then fails closed if they never land. The gate dir lives
# INSIDE the box at /run/shellbox-gate and is populated by the helper via `docker exec`
# as root — NOT a host bind mount. (A host `mktemp -d` bind mount is unreliable on
# Docker Desktop: if the temp path isn't in File Sharing the mount appears EMPTY in the
# box, so the host-written sentinel/log are never visible and the gate always times out.)
# The box runs as a non-root user with cap-drop ALL and can't write to /run, so it still
# can't forge the `ready` sentinel.
if [[ "${LOCKDOWN}" -eq 1 ]]; then
  DOCKER_ARGS+=(
    -e "SHELLBOX_LOCKDOWN_GATE=/run/shellbox-gate/ready"
    -e "SHELLBOX_LOCKDOWN_TIMEOUT=${LOCKDOWN_TIMEOUT}"
  )
fi

# Mount host Claude config tarball (entrypoint unpacks it to $HOME)
if [[ -n "${CLAUDE_CONFIG_TAR}" && -f "${CLAUDE_CONFIG_TAR}" ]]; then
  DOCKER_ARGS+=( -v "${CLAUDE_CONFIG_TAR}:/tmp/.claude-config.tar:ro" )
fi

# Tell the entrypoint which agent this box has, so it only sets up that agent.
DOCKER_ARGS+=( -e "SHELLBOX_BOX_AGENT=${AGENT}" )

# pi boxes: host config tarball, forwarded env vars (by name, so values stay off the
# docker command line; an explicit -e still wins), and the bundled extensions.
if [[ "${AGENT}" == "pi" ]]; then
  [[ -n "${PI_CONFIG_TAR}" ]] && DOCKER_ARGS+=( -v "${PI_CONFIG_TAR}:/tmp/.pi-config.tar:ro" )
  for _var in "${PI_FORWARD_ENV[@]}"; do
    [[ -n "${!_var:-}" ]] && DOCKER_ARGS+=( -e "${_var}" )
  done
  _pi_ext="${SCRIPT_DIR}/agents/pi/extensions"
  [[ -d "${_pi_ext}" ]] && DOCKER_ARGS+=( -v "${_pi_ext}:/run/shellbox-pi-extensions:ro" )
  DOCKER_ARGS+=( -e "SHELLBOX_PI_DEFAULT_MODELS=${PI_DEFAULT_MODELS}" )
fi

# Name the box if one was given or a helper needs it (above); else Docker picks one.
if [[ -n "${CONTAINER_NAME}" ]]; then
  DOCKER_ARGS+=( --name "${CONTAINER_NAME}" )
fi

# Extra mounts
if (( ${#EXTRA_MOUNTS[@]} )); then
  for m in "${EXTRA_MOUNTS[@]}"; do
    host="${m%%:*}"
    rest="${m#*:}"   # cont[:mode]
    if [[ "$host" == "$m" ]]; then
      echo "Invalid --volume '$m' (expected HOST:CONTAINER[:ro])" >&2
      exit 2
    fi

    # A bare name (no "/", not starting with "." or "~") is a named Docker volume.
    case "$host" in
      */*|.*|\~*) host_abs="$(abs_host_path "$host")" ;;
      *)         host_abs="$host" ;;
    esac
    [[ -n "${host_abs}" ]] || { echo "Could not resolve host path for mount: $m" >&2; exit 2; }

    DOCKER_ARGS+=( -v "${host_abs}:${rest}" )
  done
fi

# Env vars
if (( ${#ENV_VARS[@]} )); then
  for e in "${ENV_VARS[@]}"; do
    [[ -n "$e" ]] && DOCKER_ARGS+=( -e "$e" )
  done
fi

# Ports
if (( ${#PORTS[@]} )); then
  for p in "${PORTS[@]}"; do
    [[ -n "$p" ]] && DOCKER_ARGS+=( -p "$p" )
  done
fi

# Networks
if (( ${#NETWORKS[@]} )); then
  for net in "${NETWORKS[@]}"; do
    [[ -n "$net" ]] && DOCKER_ARGS+=( --network "$net" )
  done
fi

# --iron-proxy: the session CA (public part only), the hosts mapping and the network.
if (( ${#IRON_BOX_ARGS[@]} )); then
  DOCKER_ARGS+=( "${IRON_BOX_ARGS[@]}" )
fi

# --allow-install banner: make the relaxed-inside / locked-to-host trade explicit.
if [[ "${ALLOW_INSTALL}" -eq 1 ]]; then
  printf '\033[1;33m[shellbox:install]\033[0m install mode — the agent can install software and run freely INSIDE this box.\n' >&2
  printf '  host isolation kept: no privileged, no docker socket, no host mounts beyond the workdir; default caps minus NET_RAW/NET_ADMIN + seccomp.\n' >&2
  printf '  only host effects: outbound network%s and writes to the bind mount (%s).\n' \
    "$( [[ "${USE_BOXWALL}" -eq 1 ]] && echo " (gated by boxwall)" )" "${PWD_ABS}" >&2
  printf '  pids-limit=%s%s\n' "${PIDS_LIMIT}" "$( [[ "${USE_RUNSC}" -eq 1 ]] && echo ", gVisor on" )" >&2
fi

# Watch registrar: the container doesn't exist until `docker run` below, so spawn
# a background helper that waits for it to appear, then records its id where the
# out-of-box watcher will pick it up and scope its eBPF probes to this cgroup. The
# EXIT trap removes the registration when the box stops.
if [[ "${USE_BOXWATCH}" -eq 1 ]]; then
  mkdir -p "${WATCH_DIR}/targets"
  WATCH_TARGET_FILE="${WATCH_DIR}/targets/${CONTAINER_NAME}.json"
  (
    for _ in $(seq 1 100); do
      cid="$(docker container inspect -f '{{.Id}}' "${CONTAINER_NAME}" 2>/dev/null || true)"
      if [[ -n "${cid}" ]]; then
        printf '{"name":"%s","id":"%s"}\n' "${CONTAINER_NAME}" "${cid}" > "${WATCH_TARGET_FILE}"
        break
      fi
      sleep 0.2
    done
  ) &

  printf '\033[1;36m[shellbox:watch]\033[0m activity capture ON via out-of-box watcher %s.\n' "${BOXWATCH_NAME}" >&2
  printf '  file / network / process events -> %s (this box cannot see or disable it).\n' "${WATCH_DIR}" >&2
fi

# Host-egress block helper: the box's netns doesn't exist until `docker run` below,
# so spawn a background helper that waits for the box to be running, joins its netns
# with NET_ADMIN, and installs DROP rules for the host-local ranges — then unblocks the
# entrypoint (which is waiting) by writing <gate>/ready. The box itself keeps
# --cap-drop ALL, so it can never see this helper or remove the rules it leaves behind.
# Fail-closed: if the helper can't apply the rules, no sentinel is written and the
# entrypoint refuses to start the shell.
if [[ "${LOCKDOWN}" -eq 1 ]]; then
  # Runs INSIDE the box's network namespace (via --network container:), as root with
  # NET_ADMIN. Strategy, ordered safest-first:
  #   1. Drop every resolved address (IPv4 via iptables, IPv6 via ip6tables) of the
  #      Docker Desktop host aliases (host.docker.internal=.254,
  #      gateway.docker.internal=.1) — but NEVER the default gateway, which is our route
  #      to the internet (and on plain Linux the host itself IS the gateway). This alone
  #      blocks every host path we demonstrated, and can't touch DNS.
  #   2. Defense-in-depth: only if the resolver sits in the Docker Desktop host range,
  #      ACCEPT it explicitly and then drop the rest of 192.168.65.0/24. Gated on the
  #      carve-out so the blanket can never blackhole the box's own DNS.
  #   3. Drop link-local (incl. cloud metadata 169.254.169.254).
  # Pure bash + getent/grep/cut/sort (no iproute2); harmless on hosts without that range.
  # Every iptables call uses `-w 5` (wait up to 5s for the xtables lock) so it can't
  # fail just because the daemon is mid-flight on its own netfilter changes. Each step
  # echoes what it's doing: the helper captures this into <gate>/log, which the box
  # surfaces (read-only) if the gate ever times out — so a failure is never silent.
  LOCKDOWN_SCRIPT='set -eu
gwip=""
while read -r _if dest gw _rest; do
  [ "$dest" = "00000000" ] || continue
  gwip=$(printf "%d.%d.%d.%d" "0x${gw:6:2}" "0x${gw:4:2}" "0x${gw:2:2}" "0x${gw:0:2}")
  break
done < /proc/net/route
echo "default gateway: ${gwip:-<none>}"
for name in host.docker.internal gateway.docker.internal; do
  hips=$(getent ahosts "$name" 2>/dev/null | cut -d" " -f1 | sort -u || true)
  [ -z "$hips" ] && { echo "skip $name (unresolved)"; continue; }
  for hip in $hips; do
    [ "$hip" = "$gwip" ] && { echo "skip $name=$hip (is default gateway)"; continue; }
    echo "drop $name=$hip"
    case "$hip" in
      *:*) ip6tables -w 5 -A OUTPUT -d "$hip" -j DROP ;;
      *)   iptables -w 5 -A OUTPUT -d "$hip" -j DROP ;;
    esac
  done
done
dns=$(grep -m1 "^nameserver" /etc/resolv.conf 2>/dev/null | cut -d" " -f2 || true)
case "$dns" in
  192.168.65.*)
    echo "accept dns $dns; drop rest of 192.168.65.0/24"
    iptables -w 5 -I OUTPUT 1 -d "$dns" -j ACCEPT
    iptables -w 5 -A OUTPUT -d 192.168.65.0/24 -j DROP
    ;;
  *) echo "dns ${dns:-<none>} outside docker-desktop host range; leaving 192.168.65.0/24 alone" ;;
esac
iptables -w 5 -A OUTPUT -d 169.254.0.0/16 -j DROP
echo "host-egress DROP rules installed"'
  (
    # Stage the helper log on the HOST, then push it into the box's own filesystem with
    # `docker exec` (no bind mount involved). The box reads /run/shellbox-gate/log and
    # prints it if the gate times out; the WAIT phase is logged too, so "container never
    # went running" is distinguishable from "sidecar failed".
    _log="$(mktemp)"
    trap 'rm -f "${_log}"' EXIT
    echo "helper: waiting for container '${CONTAINER_NAME}' to report running" > "${_log}"
    _state=""
    for _ in $(seq 1 200); do
      _state="$(docker container inspect -f '{{.State.Status}}' "${CONTAINER_NAME}" 2>>"${_log}" || true)"
      [[ "${_state}" == "running" ]] && break
      sleep 0.1
    done
    echo "after wait: container state='${_state:-<empty>}'" >> "${_log}"
    if [[ "${_state}" != "running" ]]; then
      echo "FAILED: container '${CONTAINER_NAME}' never reached 'running'. The sidecar was not run." >> "${_log}"
    fi

    # Apply the DROP rules in the box's netns, retrying a few times so a transient
    # daemon/iptables hiccup doesn't strand us fail-closed.
    _ok=0
    if [[ "${_state}" == "running" ]]; then
      for _attempt in 1 2 3; do
        echo "=== host-egress block: attempt ${_attempt} ===" >> "${_log}"
        if docker run --rm \
             --cap-add NET_ADMIN --cap-add NET_RAW --user 0:0 \
             --network "container:${CONTAINER_NAME}" \
             --entrypoint /bin/bash \
             "${IMAGE_NAME}" -c "${LOCKDOWN_SCRIPT}" >> "${_log}" 2>&1; then
          _ok=1; break
        fi
        sleep 0.5
      done
    fi

    # Publish the log into the box (best-effort) and, only on a clean apply, the `ready`
    # sentinel. Both go through `docker exec` as root: /run is root-owned, so the box's
    # own non-root user (cap-drop ALL) can neither read a stale gate nor forge `ready`.
    docker exec -i --user 0:0 "${CONTAINER_NAME}" \
      /bin/sh -c 'mkdir -p /run/shellbox-gate && cat > /run/shellbox-gate/log && chmod 644 /run/shellbox-gate/log' \
      < "${_log}" >/dev/null 2>&1 || true
    if [[ "${_ok}" -eq 1 ]]; then
      docker exec --user 0:0 "${CONTAINER_NAME}" \
        /bin/sh -c ': > /run/shellbox-gate/ready' >/dev/null 2>&1 || true
    fi
    rm -f "${_log}"
  ) &

  printf '\033[1;36m[shellbox:lock]\033[0m host-egress block ON — the box cannot reach host-local services (host.docker.internal et al.).\n' >&2
  printf '  DNS, gateway, and general internet stay up. Opt out with --allow-local-host.\n' >&2
fi

# Run bash shell, or run provided command
# No exec — EXIT trap must fire to clean up temp files.
# Note: the agent never auto-launches; you always land in a shell (or run the
# command you passed) and start the agent yourself.
if [[ $# -gt 0 ]]; then
  docker "${DOCKER_ARGS[@]}" "${IMAGE_NAME}" bash -lc '"$@"' _ "$@"
else
  docker "${DOCKER_ARGS[@]}" "${IMAGE_NAME}"
fi

# Stop shell from parsing the embedded Dockerfile below
exit $?
}
__SHELLBOX_DOCKERFILE__
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive

# Selected agent (claude|pi); "none" only for a raw docker build that
# passes no build-arg (shellbox always passes one, defaulting to claude). Declared
# once for the whole stage so every RUN below can branch on it; folded into
# shellbox's image tag + cache key so agent images are distinct and cached.
ARG AGENT=none

# apt over HTTPS: the base image ships http:// sources and no CA store, so install
# just ca-certificates over the default http:// first (apt still verifies it against
# Ubuntu's signed archive index; http only reveals which package was fetched), then
# switch the sources to https:// for everything else.
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates \
  && sed -i 's|http://|https://|g' /etc/apt/sources.list.d/ubuntu.sources \
  && rm -rf /var/lib/apt/lists/*

RUN apt-get update && apt-get install -y --no-install-recommends \
    bash ca-certificates curl wget less \
    vim tmux git openssh-client \
    python3 python3-pip python3-venv \
    build-essential pkg-config \
    ripgrep fd-find nodejs \
    sudo iptables \
  && rm -rf /var/lib/apt/lists/*

# fd on Ubuntu is typically installed as fdfind; add a convenient symlink
RUN ln -sf "$(command -v fdfind)" /usr/local/bin/fd || true

# pi (--agent pi) needs Node >= 22.19, newer than Ubuntu 24.04's apt nodejs (18).
# Install the latest official Node 22 build into /usr/local (ahead of /usr/bin on
# PATH), checked against nodejs.org's SHASUMS256.txt (catches a corrupt download;
# same origin, so not a signature). Other agents skip it.
RUN set -eux; if [ "${AGENT}" = pi ]; then \
      case "$(dpkg --print-architecture)" in \
        amd64) node_arch=x64 ;; arm64) node_arch=arm64 ;; \
        *) echo "unsupported arch for Node: $(dpkg --print-architecture)" >&2; exit 1 ;; \
      esac; \
      base=https://nodejs.org/dist/latest-v22.x; \
      cd /tmp; \
      curl -fsSLO "${base}/SHASUMS256.txt"; \
      tarball="$(grep -oE "node-v[0-9.]+-linux-${node_arch}\.tar\.gz$" SHASUMS256.txt | head -n1)"; \
      curl -fsSLO "${base}/${tarball}"; \
      grep " ${tarball}\$" SHASUMS256.txt | sha256sum -c -; \
      tar -xzf "${tarball}" -C /usr/local --strip-components=1 --no-same-owner; \
      rm -f "${tarball}" SHASUMS256.txt; \
      node --version; npm --version; \
    fi

# Create container user with the host caller's UID/GID
ARG HOST_UID
ARG HOST_GID
ARG USERNAME=dev
RUN set -eux; \
    # Handle GID: reuse existing group or create one \
    existing_group="$(getent group "${HOST_GID}" | cut -d: -f1 || true)"; \
    if [ -n "${existing_group}" ]; then \
      group_name="${existing_group}"; \
    else \
      groupadd -g "${HOST_GID}" "${USERNAME}"; \
      group_name="${USERNAME}"; \
    fi; \
    # Handle UID: if already taken, hijack that user instead of creating a new one \
    existing_user="$(getent passwd "${HOST_UID}" | cut -d: -f1 || true)"; \
    if [ -n "${existing_user}" ]; then \
      usermod -l "${USERNAME}" -d "/home/${USERNAME}" -m -g "${group_name}" -s /bin/bash "${existing_user}"; \
    else \
      useradd -m -u "${HOST_UID}" -g "${group_name}" -s /bin/bash "${USERNAME}"; \
    fi; \
    echo "${USERNAME} ALL=(ALL) NOPASSWD:ALL" > "/etc/sudoers.d/${USERNAME}"; \
    chmod 0440 "/etc/sudoers.d/${USERNAME}"; \
    mkdir -p /home/dev/work; \
    chown -R "${HOST_UID}:${HOST_GID}" /home/dev/work || true

# Helper: apply the Claude Code toggles above, each gated by an
# env var passed in at runtime (so toggling needs no rebuild). Runs in-container
# (python3 is always present here), so it works even if the host lacked python3.
#   SHELLBOX_TRUST_WORKDIR=1            -> hasTrustDialogAccepted in ~/.claude.json
#   SHELLBOX_ACCEPT_BYPASS_PERMISSIONS=1 -> skipDangerousModePermissionPrompt in
#                                          ~/.claude/settings.json (documented key)
#   SHELLBOX_SKIP_FULLSCREEN_UPSELL=1    -> fullscreenUpsellSeenCount=3 in ~/.claude.json
#                                          (Claude stops asking after 3 impressions)
#   SHELLBOX_SKIP_WEBFETCH_PREFLIGHT=1   -> skipWebFetchPreflight in ~/.claude/settings.json
#                                          (no hostname check against Anthropic's blocklist)
RUN printf '%s\n' \
  'import json, os, sys' \
  'def truthy(v): return str(v).strip().lower() in ("1", "true", "yes", "on")' \
  'def load(p):' \
  '    try:' \
  '        with open(p) as f: return json.load(f)' \
  '    except Exception:' \
  '        return {}' \
  'def save(p, d):' \
  '    os.makedirs(os.path.dirname(p), exist_ok=True)' \
  '    with open(p, "w") as f: json.dump(d, f, indent=2)' \
  'home = os.path.expanduser("~")' \
  'workdir = sys.argv[1] if len(sys.argv) > 1 else os.getcwd()' \
  'if truthy(os.environ.get("SHELLBOX_TRUST_WORKDIR")):' \
  '    p = os.path.join(home, ".claude.json")' \
  '    d = load(p)' \
  '    proj = d.setdefault("projects", {}).setdefault(workdir, {})' \
  '    proj["hasTrustDialogAccepted"] = True' \
  '    proj.setdefault("projectOnboardingSeenCount", 1)' \
  '    save(p, d)' \
  'p = os.path.join(home, ".claude", "settings.json")' \
  'for var, key in (("SHELLBOX_ACCEPT_BYPASS_PERMISSIONS", "skipDangerousModePermissionPrompt"),' \
  '                 ("SHELLBOX_SKIP_WEBFETCH_PREFLIGHT", "skipWebFetchPreflight")):' \
  '    if truthy(os.environ.get(var)):' \
  '        s = load(p)' \
  '        s[key] = True' \
  '        save(p, s)' \
  'if truthy(os.environ.get("SHELLBOX_SKIP_FULLSCREEN_UPSELL")):' \
  '    p = os.path.join(home, ".claude.json")' \
  '    d = load(p)' \
  '    d["fullscreenUpsellSeenCount"] = max(int(d.get("fullscreenUpsellSeenCount") or 0), 3)' \
  '    save(p, d)' \
  > /usr/local/bin/ensure-claude-config.py

# Helper: tidy pi's config at startup.
#   - A blank models.json or settings.json (e.g. emptied on the host) is a parse
#     error in pi, so each becomes a valid empty config.
#   - The first SHELLBOX_PI_DEFAULT_MODELS entry ("provider/id") whose
#     <PROVIDER>_API_KEY is set becomes the default model, unless the settings
#     already name one. Unreadable files are left alone.
RUN printf '%s\n' \
  'import json, os' \
  'home = os.path.expanduser("~/.pi/agent")' \
  'def text(name):' \
  '    p = os.path.join(home, name)' \
  '    return open(p, encoding="utf-8-sig").read().strip() if os.path.exists(p) else None' \
  'def save(name, data):' \
  '    os.makedirs(home, exist_ok=True)' \
  '    with open(os.path.join(home, name), "w") as f: json.dump(data, f, indent=2)' \
  'for name, empty in (("models.json", {"providers": {}}), ("settings.json", {})):' \
  '    if text(name) == "": save(name, empty)' \
  'for entry in os.environ.get("SHELLBOX_PI_DEFAULT_MODELS", "").split():' \
  '    provider, _, model = entry.partition("/")' \
  '    if os.environ.get(provider.upper() + "_API_KEY"):' \
  '        settings = json.loads(text("settings.json") or "{}")' \
  '        if not (settings.get("defaultProvider") or settings.get("defaultModel")):' \
  '            settings.update(defaultProvider=provider, defaultModel=model)' \
  '            save("settings.json", settings)' \
  '        break' \
  > /usr/local/bin/ensure-pi-config.py

# Entrypoint: sets up the box's agent from the host config, prints a summary
RUN printf '%s\n' \
  '#!/bin/bash' \
  '# Set up only the agent this box has (claude when unset).' \
  'case "${SHELLBOX_BOX_AGENT:-claude}" in' \
  '  claude)' \
  '    if [ -f /tmp/.claude-config.tar ]; then' \
  '      tar xf /tmp/.claude-config.tar -C "$HOME" 2>/dev/null || true' \
  '    fi' \
  '    python3 /usr/local/bin/ensure-claude-config.py "$(pwd)" 2>/dev/null || true' \
  '    printf "\033[1;36m[shellbox]\033[0m Claude config:\n"' \
  '    if [ -f /tmp/.claude-config.tar ]; then' \
  '      printf "  %s/.claude/   (copied from host)\n" "$HOME"' \
  '    else' \
  '      printf "  %s/.claude/   -- not found on host\n" "$HOME"' \
  '    fi' \
  '    if [ ! -f "$HOME/.claude/.credentials.json" ] && [ -z "${ANTHROPIC_API_KEY:-}" ]; then' \
  '      printf "  no login copied: run /login in claude (on macOS it lives in the Keychain)\n"' \
  '    fi' \
  '    if [ -d "$(pwd)/.claude" ]; then' \
  '      printf "  %s/.claude/   (mounted from project)\n" "$(pwd)"' \
  '    fi' \
  '    acc=""' \
  '    case "${SHELLBOX_TRUST_WORKDIR:-}" in 1|true|yes|on) acc="folder-trust" ;; esac' \
  '    case "${SHELLBOX_ACCEPT_BYPASS_PERMISSIONS:-}" in 1|true|yes|on) acc="${acc:+$acc, }bypass-permissions" ;; esac' \
  '    case "${SHELLBOX_SKIP_FULLSCREEN_UPSELL:-}" in 1|true|yes|on) acc="${acc:+$acc, }fullscreen-prompt" ;; esac' \
  '    case "${SHELLBOX_SKIP_WEBFETCH_PREFLIGHT:-}" in 1|true|yes|on) acc="${acc:+$acc, }no-webfetch-preflight" ;; esac' \
  '    if [ -n "$acc" ]; then' \
  '      printf "\033[1;36m[shellbox]\033[0m Claude toggles: %s\n" "$acc"' \
  '    fi' \
  '    ;;' \
  '  pi)' \
  '    mkdir -p "$HOME/.pi/agent"' \
  '    if [ -f /tmp/.pi-config.tar ]; then' \
  '      tar xf /tmp/.pi-config.tar -C "$HOME/.pi/agent" 2>/dev/null || true' \
  '    fi' \
  '    if [ -d /run/shellbox-pi-extensions ]; then' \
  '      mkdir -p "$HOME/.pi/agent/extensions"' \
  '      cp -r --update=none /run/shellbox-pi-extensions/. "$HOME/.pi/agent/extensions/"' \
  '    fi' \
  '    python3 /usr/local/bin/ensure-pi-config.py 2>/dev/null || true' \
  '    printf "\033[1;36m[shellbox]\033[0m pi config:\n"' \
  '    if [ -f /tmp/.pi-config.tar ]; then' \
  '      printf "  %s/.pi/agent/   (copied from host)\n" "$HOME"' \
  '    else' \
  '      printf "  %s/.pi/agent/   -- not found on host (use /login in pi)\n" "$HOME"' \
  '    fi' \
  '    if [ -d "$(pwd)/.pi" ]; then' \
  '      printf "  %s/.pi/         (mounted from project)\n" "$(pwd)"' \
  '    fi' \
  '    providers=""' \
  '    [ -n "${OLLAMA_API_KEY:-}" ] && providers="ollama"' \
  '    [ -n "${VENICE_API_KEY:-}" ] && providers="${providers:+$providers, }venice"' \
  '    [ -n "${OPENROUTER_API_KEY:-}" ] && providers="${providers:+$providers, }openrouter"' \
  '    [ -n "${OLLAMA_LAN_URL:-}" ] && providers="${providers:+$providers, }ollama-lan"' \
  '    if [ -n "$providers" ]; then' \
  '      printf "  model providers: %s (pick in /model)\n" "$providers"' \
  '    else' \
  '      printf "  no model provider set (export OLLAMA_API_KEY, OLLAMA_LAN_URL, VENICE_API_KEY or OPENROUTER_API_KEY, or /login in pi)\n"' \
  '    fi' \
  '    printf "  start it with:  pi\n"' \
  '    ;;' \
  'esac' \
  '# Host-egress block gate: wait until the out-of-box helper has installed the DROP' \
  '# rules (it writes <gate>/ready). Fail-closed: refuse to start if they never land,' \
  '# so the box never runs with host-local services reachable.' \
  'if [ -n "${SHELLBOX_LOCKDOWN_GATE:-}" ]; then' \
  '  _tries=0; _max="${SHELLBOX_LOCKDOWN_TIMEOUT:-200}"' \
  '  while [ ! -f "${SHELLBOX_LOCKDOWN_GATE}" ]; do' \
  '    _tries=$((_tries+1))' \
  '    if [ "${_tries}" -gt "${_max}" ]; then' \
  '      printf "\033[1;31m[shellbox]\033[0m FATAL: host-egress block was not applied in time; refusing to start (fail-closed).\n" >&2' \
  '      _gatelog="$(dirname "${SHELLBOX_LOCKDOWN_GATE}")/log"' \
  '      if [ -s "${_gatelog}" ]; then' \
  '        printf "  --- host-egress helper log ---\n" >&2' \
  '        sed "s/^/  /" "${_gatelog}" >&2' \
  '        printf "  -------------------------------\n" >&2' \
  '      else' \
  '        printf "  (no helper log was produced — the netns sidecar never ran; check that the Docker daemon is reachable.)\n" >&2' \
  '      fi' \
  '      printf "  Rebuild the image (--rebuild) or, to allow host access on purpose, rerun with --allow-local-host.\n" >&2' \
  '      exit 1' \
  '    fi' \
  '    sleep 0.1' \
  '  done' \
  '  printf "\033[1;36m[shellbox]\033[0m host-egress block active: host-local services are unreachable from this box.\n"' \
  'fi' \
  'exec "$@"' \
  > /usr/local/bin/entrypoint.sh && chmod +x /usr/local/bin/entrypoint.sh

WORKDIR /home/dev/work
USER dev

RUN printf "%s\n" \
  'export PS1="\[\e[1;32m\](shellbox)\[\e[0m\] \u@\h:\w\$ "' \
  'export PIP_DISABLE_PIP_VERSION_CHECK=1' \
  'export PATH="$HOME/.local/bin:$PATH"  # where the claude (and pi) installers land' \
  >> ~/.bashrc

# Install the selected agent with its official installer (only that one, so a pi
# box has no Claude and vice versa). Network is available at BUILD time; boxwall
# only gates the running box's egress.
#   - claude: lands in ~/.local/bin.
#   - pi:     needs the Node 22 above; links `pi` into the first writable PATH dir,
#             so give it ~/.local/bin.
RUN set -eux; \
    case "${AGENT}" in \
      claude) \
        curl -fsSL https://claude.ai/install.sh | bash ;; \
      pi) \
        mkdir -p "$HOME/.local/bin"; \
        curl -fsSL https://pi.dev/install.sh \
          | PATH="$HOME/.local/bin:$PATH" sh; \
        PI_OFFLINE=1 "$HOME/.local/bin/pi" --version ;; \
    esac

# UTF-8 locale so Unicode output (agent TUIs, box-drawing, emoji) renders instead
# of "?" — the default C/POSIX locale is ASCII-only. C.UTF-8 is built into glibc,
# so no locales package is needed. Placed last so it only re-runs the cheap final
# layers on a rebuild.
ENV LANG=C.UTF-8 LC_ALL=C.UTF-8

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["bash", "-l"]
