# =====================================================================
# Agent Safehouse wrappers
#
# Sandbox grants repo: https://github.com/trabianmatt/safehouse (private)
# Binary:              safehouse (installed via Homebrew)
# Upstream docs:       https://agent-safehouse.dev/docs/
#
# Usage:
#   safe <cmd>       — run any command inside the sandbox
#   safe-claude      — Claude Code (permission prompts disabled;
#                       sandbox is the real security layer)
#   safe-codex       — Codex CLI
#   safe-opencode    — opencode CLI
#   safe-antigravity — T3 Antigravity ACP
#   safe-pi / pi     — pi-coding-agent. `pi` is aliased to `safe-pi`
#                       so it always runs sandboxed by default
#                       (unlike claude/codex, which have an opt-in
#                       safe- prefix).
#   safe-omp / omp   — oh-my-pi. Same default-sandboxed alias pattern
#                       as pi.
#
# Trusted operator sessions only (one launch, never export globally):
#   SAFEHOUSE_OPERATOR_DOCKER=1 safe-codex   # or safe-claude
# For a T3 operator, set the same variable only on its safe-* launcher.
# Every process in that session can control Docker Desktop, including
# starting containers with host mounts and reading secrets. End the session
# to drop access. Bare safe and ordinary agent launches stay unchanged.
#
# The wrappers grant: workdir rw (default), clipboard (pbcopy/pbpaste),
# plus whatever custom grants live in the personal overrides profile.
# `--trust-workdir-config` lets a project drop a `.safehouse` file
# in its root to add project-scoped grants without touching this file.
#
# Split: integration-specific secrets live in local-overrides.sb (Slack
# token, OAuth dirs, Readwise key). Infrastructure grants (PATH env,
# read/exec on tool install dirs) live here as flags. --add-dirs-ro
# auto-generates the ancestor-literal grants safehouse expects; doing
# the same in .sb requires hand-rolling those rules.
# =====================================================================

export SAFEHOUSE_APPEND_PROFILE="$HOME/dev/safehouse/local-overrides.sb"

# AWS env-var passthrough — internal helper used by the session wrappers
# (safe-claude / safe-codex / safe-pi / safe-omp).
#
# Detects AWS_ACCESS_KEY_ID in the parent env (typically populated by
# `eval "$(mesh login --export ...)"`) and prompts whether to pass the
# four standard STS env vars (AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY /
# AWS_SESSION_TOKEN / AWS_REGION) through into the sandboxed session.
#
# Why explicit consent: STS session creds in the parent env are scoped
# to a specific assumed role and have real blast radius (pulumi up,
# `aws *` writes, etc.). The prompt makes the grant intentional — easy
# to refuse on a session that doesn't need it.
#
# Defaults:
#   - No AWS_ACCESS_KEY_ID in env → no prompt, no passthrough.
#   - Interactive: prompts; default answer is N (Enter or any non-y key).
#   - Non-interactive: skips passthrough.
#   - SAFEHOUSE_PASS_AWS=1: skip prompt, auto-pass.
#   - SAFEHOUSE_PASS_AWS=0: skip prompt, auto-deny.
#
# Prints the --env-pass arg on stdout if passthrough is approved;
# silent otherwise. Status / prompt output goes to stderr.
_safe_aws_passthrough_arg() {
  [[ -z "${AWS_ACCESS_KEY_ID:-}" ]] && return 0
  local answer
  if [[ -n "${SAFEHOUSE_PASS_AWS:-}" ]]; then
    answer="${SAFEHOUSE_PASS_AWS}"
  elif [[ -t 0 ]]; then
    print -u2 "safe: AWS session credentials detected (key ${AWS_ACCESS_KEY_ID:0:4}…)."
    local reply
    read -k 1 "reply?      Pass AWS_* into sandbox? [y/N] "
    print -u2 ""
    [[ "$reply" =~ ^[Yy]$ ]] && answer=1 || answer=0
  else
    answer=0
  fi
  if [[ "$answer" == "1" ]]; then
    print -u2 "safe: AWS env vars will be passed into sandbox."
    print -- "--env-pass=AWS_ACCESS_KEY_ID,AWS_SECRET_ACCESS_KEY,AWS_SESSION_TOKEN,AWS_REGION"
  else
    print -u2 "safe: AWS env vars NOT passed (set SAFEHOUSE_PASS_AWS=1 to skip prompt)."
  fi
}

# PATH self-sufficiency for the ~/.local/bin shims.
#
# The safe-* shims are invoked directly by GUI apps (T3 Code stores an
# absolute `binaryPath` per agent) and by launchd, not from an interactive
# shell. A `#!/bin/zsh` shim sources ~/.zshenv and nothing else, so it never
# sees the PATH additions made in .zshrc -- which is the only place
# ~/.opencode/bin is added. The failure is silent and misleading: the
# sandboxed command is simply not found, the wrapper exits 127 with empty
# stdout, and the caller blames the agent instead of the PATH ("Unable to
# determine OpenCode version from `opencode --version` output").
#
# claude and codex hide the bug because they live in ~/.local/bin alongside
# the shims themselves; opencode lives in its own ~/.opencode/bin, so it is
# the one that breaks. safehouse itself (/opt/homebrew/bin) is equally
# exposed under a bare launchd PATH.
#
# Prepending here rather than in each shim keeps one copy, and covers the
# inner command too: `safe` forwards PATH into the sandbox via --env-pass.
# Idempotent, so sourcing this file from an interactive shell is a no-op.
_safe_ensure_path() {
  local d
  for d in /opt/homebrew/bin "$HOME/.local/bin" "$HOME/.opencode/bin"; do
    [[ -d "$d" && ":$PATH:" != *":$d:"* ]] && PATH="$d:$PATH"
  done
  export PATH
}

# Private, data-only rules: canonical launch root|sibling worktree family.
# Never execute project-controlled code before starting the sandbox.
_safe_worktree_reads() {
  local config="$HOME/dev/safehouse/worktree-reads.conf"
  local base="$HOME/.t3/worktrees" launch="${PWD:A}" root family target
  [[ -f "$config" && -r "$config" && ! -L "$config" ]] || return 0
  while IFS='|' read -r root family || [[ -n "$root" ]]; do
    [[ "$root" == "$HOME/"* && ( "$launch" == "$root" || "$launch" == "$root/"* ) ]] || continue
    [[ -n "$family" && "$family" != .* && "$family" != *[^a-zA-Z0-9._-]* ]] || continue
    target="$base/$family"
    [[ -d "$target" && "${target:A}" == "$target" ]] || continue
    extra_args+=("--add-dirs-ro=$target")
  done < "$config"
  return 0
}

# Only opted-in project launches share the coordination database. SQLite
# needs its directory for WAL files. Keep the executable outside that grant.
_safe_coordination_grants() {
  local config="$HOME/dev/safehouse/coordination-roots.conf"
  local base="$HOME/.local/state/mesh-coordination" launch="${PWD:A}" root
  local entry="$base/current.mjs" data="$base/data" bundle
  [[ -f "$config" && -r "$config" && ! -L "$config" ]] || return 0
  while IFS= read -r root || [[ -n "$root" ]]; do
    [[ "$root" == "$HOME/"* && ( "$launch" == "$root" || "$launch" == "$root/"* ) ]] || continue
    bundle="${entry:A}"
    [[ -f "$entry" && "${bundle:h}" == "$base/releases" && "$bundle" == *.mjs ]] || return 0
    [[ -d "$data" && "${data:A}" == "$data" ]] || return 0
    extra_args+=("--add-dirs-ro=$entry" "--add-dirs=$data")
    break
  done < "$config"
  return 0
}

_safe_desk_grants() {
  local launch="${PWD:A}" locks="$HOME/.cache/local-feedback/locks" root
  local es_git="$HOME/dev/clients/evans-sternau/evans-sternau-mesh-apps/.git"
  for root in "$HOME/dev/mesh/desk-local" "$HOME/.t3/worktrees/desk-local" "$HOME/dev/mesh/mesh-desk"; do
    if [[ "$launch" == "$root" || "$launch" == "$root/"* ]]; then
      # Desk's feedback watcher needs one shared SQLite lock per checkout.
      if [[ -d "$locks" && "${locks:A}" == "$locks" ]]; then
        extra_args+=("--add-dirs=$locks")
      fi
      # git show in a linked ES worktree reads objects and refs from the common directory.
      if [[ -d "$es_git" && "${es_git:A}" == "$es_git" ]]; then
        extra_args+=("--add-dirs-ro=$es_git")
      fi
      break
    fi
  done
  return 0
}

# Turbo in an ES worktree shares the primary checkout's cache. Never
# grant the rest of .turbo or follow a redirected cache outside the repo.
_safe_es_turbo_cache() {
  local repo="$HOME/dev/clients/evans-sternau/evans-sternau-mesh-apps"
  local launch="${PWD:A}" cache="$repo/.turbo/cache"
  [[ "$launch" == "$HOME/.t3/worktrees/evans-sternau-mesh-apps/"* ||
     "$launch" == "$repo/.worktrees/"* ]] || return 0
  [[ -d "$cache" && "${cache:A}" == "$cache" ]] || return 0
  extra_args+=("--add-dirs=$cache")
}

# --enable=docker also opens other runtimes and directories. Grant just
# connect() to the local socket that failed during the dev-evans preflight.
_safe_owned_socket() {
  [[ -S "$1" && -O "$1" && "${1:A}" == "$1" ]]
}

_safe_operator_docker() {
  local socket="/Users/mattdean/.docker/run/docker.sock"
  local profile="$HOME/.dotfiles/zsh/operator-docker.sb"
  if [[ "$HOME/.docker/run/docker.sock" != "$socket" ||
        ! -f "$profile" || ! -O "$profile" || "${profile:A}" != "$profile" ]] ||
     ! _safe_owned_socket "$socket"; then
    print -u2 "safe: refusing Docker access. Expected owned, canonical $socket and $profile."
    return 1
  fi
  extra_args+=("--append-profile=$profile")
}

# T3 uses the same agent launcher for every operator at the me-current root.
# Opt in with mkdir -m 700 ~/.pulumi/ssm-tmp. To opt out, rmdir the empty
# directory. Relaunch after either change. On the tunnel command only, set
# TMPDIR="$HOME/.pulumi/ssm-tmp". Any process in that session may bind or
# connect to these mux names.
_safe_ssm_private_dir() {
  [[ -d "$1" && -O "$1" && "${1:A}" == "$1" &&
     "$(/usr/bin/stat -f '%Lp' "$1")" == 700 ]]
}

_safe_operator_ssm() {
  local root="/Users/mattdean/dev/me-current"
  # T3's shared Codex app-server starts in HOME and serves multiple projects.
  [[ "$HOME" == /Users/mattdean && "${PWD:A}" == "$PWD" ]] || return 0
  # Only the approved ES recovery checkout, not sibling worktrees.
  local es_recovery="/Users/mattdean/.t3/worktrees/evans-sternau-mesh-apps/feat-mesh-4482-local-wa-896bf83531c39f4d"
  [[ "$PWD" == "$root" || ( "$PWD" == "$es_recovery" && "${1:t}" == antigravity ) ||
     ( "$PWD" == "$HOME" && "$1" == codex && "${2:-}" == app-server ) ]] || return 0
  local parent="$HOME/.pulumi" dir="$HOME/.pulumi/ssm-tmp"
  local profile="$HOME/.dotfiles/zsh/operator-ssm.sb"
  [[ -f "$profile" && -O "$profile" && "${profile:A}" == "$profile" ]] || return 0
  _safe_ssm_private_dir "$parent" || return 0
  _safe_ssm_private_dir "$dir" || return 0
  extra_args+=("--append-profile=$profile")
}

safe() {
  # Probing the blocked TeX directory turns missing commands into spawn EPERM.
  # Keep the filtered PATH local to this launch.
  local -x PATH="$PATH"
  path=("${(@)path:#/Library/TeX/texbin}")
  _safe_ensure_path
  # Internal flag: `--ask-aws` (consumed here, not forwarded) opts a call
  # into the AWS-env passthrough prompt. Session wrappers below use it;
  # ad-hoc `safe <cmd>` calls don't, so scripted use stays AWS-blind by
  # default unless the caller adds the flag explicitly.
  local ipc_policy_extra=""
  local extra_args=()
  if [[ "${1:-}" == "--ask-aws" ]]; then
    shift
    if [[ "$1" == --lab-sso-profile && "$3" == claude && "${funcstack[3]}" == safe-claude ]]; then
      extra_args+=("--append-profile=$2")
      shift 2
    fi
    # Keep provider-specific runtime state and server credentials isolated.
    case "${1:t}" in
      opencode)
        extra_args+=("--env-pass=OPENCODE_PASSWORD,OPENCODE_SERVER_PASSWORD,OPENCODE_SERVER_USERNAME,OPENCODE_CONFIG_CONTENT,OPENCODE_CONFIG,OPENCODE_CONFIG_DIR,OPENCODE_DISABLE_AUTOUPDATE")
        ;;
      antigravity)
        local ag_profile="$HOME/.t3/userdata/providers/antigravity/ac0a3dfd6dddb20962cecff6ee5fe65e19d3923be20e52c5ab52ff877f7e4c32"
        local ag_root="$HOME/.t3/tools/antigravity-acp/darwin-arm64/versions"
        [[ -d "$ag_profile" && "${ag_profile:A}" == "$ag_profile" &&
           "$1" == "$ag_root/"*/antigravity && "${1:A}" == "$1" ]] || {
          print -u2 'Safehouse: expected the T3 Antigravity runtime and profile'
          return 1
        }
        # T3 links this single config into the ACP profile.
        ipc_policy_extra='(allow file-read* (home-literal "/.gemini/config/mcp_config.json"))'
        extra_args+=("--add-dirs-ro=${1:h}" "--add-dirs=$ag_profile"
          "--env-pass=GEMINI_HOME,AGY_ACP_FORCE_FILE_STORAGE,AGY_CLI_FORCE_FILE_TOKEN_STORAGE,AGY_CLI_DISABLE_AUTO_UPDATE,SSH_CONNECTION,BROWSER,PYTHONUNBUFFERED,ELECTRON_RUN_AS_NODE,SSL_CERT_FILE,SSL_CERT_DIR,GEMINI_API_KEY,GOOGLE_API_KEY")
        ;;
    esac
    # T3 uses <project>/<checkout> for all worktree families. Limit sibling
    # writes to runtime state. No build outputs, Git metadata or source trees.
    if [[ "$HOME" == /Users/mattdean ]]; then
      local checkout='/Users/mattdean/[.]t3/worktrees/[A-Za-z0-9][-A-Za-z0-9._]*/[A-Za-z0-9][-A-Za-z0-9._]*'
      local desk_build='desk-[A-Za-z0-9][-A-Za-z0-9._]*'
      ipc_policy_extra+=$'\n'"(allow file-read-metadata
  (regex #\"^${checkout}(/apps|/apps/desk|/apps/desk/runtime|/build|/build/${desk_build})?$\"))
(allow file-read* file-write*
  (regex #\"^${checkout}(/apps/desk/runtime|/build/${desk_build})?/[.]local-state(/.*)?$\"))"
    fi
    # All agent providers can start and use these two userspace VPN daemons.
    if [[ "$HOME" == /Users/mattdean ]]; then
      # MESH-4575 uses an isolated tmux server, never the live default socket.
      if (( UID == 501 )); then
        local test_socket='^(/private)?/tmp/(tmux-501/mesh4575-test(-[0-9]+)?|es-desk-tmux-501/tmux-501/mesh4575-(test(-[0-9]+)?|[0-9]+))'
        ipc_policy_extra+=$'\n'"(allow file-read* file-write* (regex #\"${test_socket}([.]lock)?$\"))
(allow network-bind network-inbound (local unix-socket (path-regex #\"${test_socket}$\")))
(allow network-outbound (remote unix-socket (path-regex #\"${test_socket}$\")))"
      fi
      ipc_policy_extra+=$'\n''(allow network-bind network-inbound
  (local unix-socket (path-literal "/Users/mattdean/.config/mesh/tailscale/mesh/tailscaled.sock"))
  (local unix-socket (path-literal "/Users/mattdean/.config/mesh/tailscale/mesh-lab/tailscaled.sock")))
(allow network-outbound
  (remote unix-socket (path-literal "/Users/mattdean/.config/mesh/tailscale/mesh/tailscaled.sock"))
  (remote unix-socket (path-literal "/Users/mattdean/.config/mesh/tailscale/mesh-lab/tailscaled.sock")))'
    fi
    _safe_worktree_reads
    _safe_coordination_grants
    _safe_desk_grants
    _safe_es_turbo_cache
    _safe_operator_ssm "$1" "${2:-}"
    if [[ "${SAFEHOUSE_OPERATOR_DOCKER:-}" == 1 ]]; then
      _safe_operator_docker || return 1
    fi
    local aws_pass
    aws_pass=$(_safe_aws_passthrough_arg)
    [[ -n "$aws_pass" ]] && extra_args+=("$aws_pass")
  fi
  # Extra env-var passthrough (comma-list). safehouse only forwards whitelisted
  # env vars into the sandbox, so session wrappers set SAFEHOUSE_EXTRA_ENV_PASS
  # to forward e.g. AGENT_BROWSER_ARGS. Bare `safe` leaves it unset.
  [[ -n "${SAFEHOUSE_EXTRA_ENV_PASS:-}" ]] && extra_args+=("--env-pass=$SAFEHOUSE_EXTRA_ENV_PASS")
  # Base grants are clipboard and chromium-headless; callers add features via
  # SAFEHOUSE_EXTRA_ENABLE (composed into one comma-list so they don't
  # override the base). e.g. agent-browser → agent-browser's full Chromium.
  #
  # chromium-headless is in the base because agents launch Playwright
  # constantly (tests, render checks, screenshots). Without it, Chromium's
  # mach-register of org.chromium.Chromium.MachPortRendezvousServer.<pid> is
  # denied and headless_shell aborts at startup (EXC_BREAKPOINT), costing an
  # agent turn plus a ReportCrash/Jamf cycle per attempt. 5c8f8b5 (2026-12-14)
  # dropped the session-level agent-browser grant that used to cover this;
  # crashes began 2026-12-18. The feature implies gpu. Chromium's own inner
  # sandbox still cannot nest inside Seatbelt, so launches inside Safehouse
  # keep Playwright's default chromiumSandbox:false (--no-sandbox).
  # Hosts without the MBP4 profile retain their normal Safehouse policy.
  # Generate the socket grant even if the caller has a custom TMPDIR.
  # Keep the profile alive through Safehouse's policy compilation with =(…).
  local ipc_bin="$HOME/dev/safehouse/bin" ipc_policy
  local TMPPREFIX="$HOME/.safehouse-tsx-"
  if [[ -f "$ipc_bin/tsx-profile.zsh" ]]; then
    ipc_policy=$(/bin/zsh -f "$ipc_bin/tsx-profile.zsh") || return 1
    # Match by basename so Safehouse still selects each provider's own profile.
    case "${1:t}" in
      codex|claude|pi|omp|opencode|antigravity)
        if [[ -x "$ipc_bin/providers/${1:t}" ]]; then
          extra_args+=("--add-dirs-ro=$ipc_bin")
          set -- "$ipc_bin/providers/${1:t}" "$@"
        fi ;;
    esac
  elif [[ -f "$HOME/dev/safehouse/tsx-ipc.sb" ]]; then
    ipc_policy=$(<"$HOME/dev/safehouse/tsx-ipc.sb")
  else
    print -u2 'Safehouse: missing tsx IPC policy'
    return 1
  fi
  safehouse \
    --append-profile="$SAFEHOUSE_APPEND_PROFILE" \
    --append-profile =(print -r -- "$ipc_policy"; print -r -- "$ipc_policy_extra") \
    --enable="clipboard,chromium-headless${SAFEHOUSE_EXTRA_ENABLE:+,$SAFEHOUSE_EXTRA_ENABLE}" \
    --trust-workdir-config \
    --env-pass=PATH \
    "${extra_args[@]}" \
    --add-dirs-ro="$HOME/.local/bin:$HOME/.local/share/uv/tools/trabian-google" \
    "$@"
}

# Agent sessions add process-control (host process enumeration + signalling)
# on top of the base grants, restoring what 5c8f8b5 dropped. Matt re-approved
# 2026-12-19. Bare `safe <cmd>` stays without it. A caller's own
# SAFEHOUSE_EXTRA_ENABLE is kept and appended. Full-browser grants
# (agent-browser, playwright-chrome) remain opt-in via that variable.
_safe_agent_session() {
  SAFEHOUSE_EXTRA_ENABLE="process-control${SAFEHOUSE_EXTRA_ENABLE:+,$SAFEHOUSE_EXTRA_ENABLE}" \
    safe --ask-aws "$@"
}

# Immediately before the trusted queue operator launch, run from the host:
#   mkdir -m 700 ~/.mesh-lab-sso-once
# Cancel with rmdir before launch. The next safe-claude at this exact root
# consumes it within 120s. End that provider to revoke both sensitive reads.
safe-claude() {
  local marker="$HOME/.mesh-lab-sso-once" root="/Users/mattdean/dev/me-current"
  if [[ "$PWD" == "$root" && "${PWD:A}" == "$root" && "$HOME" == /Users/mattdean &&
        "${1:-}" != (--version|-v|--help|-h) && ( -e "$marker" || -L "$marker" ) ]]; then
    local helper="$HOME/.dotfiles/zsh/operator-sso.py"
    [[ -f "$helper" && -O "$helper" && "${helper:A}" == "$helper" ]] || return 1
    local policy TMPPREFIX="$HOME/.operator-sso-"
    policy=$(/usr/bin/python3 -IS "$helper") || return 1
    # zsh removes the private temporary profile when the command returns.
    # --add-dirs-ro would also grant listings of the AWS directories.
    SAFEHOUSE_PASS_AWS=0 _safe_agent_session --lab-sso-profile =(print -r -- "$policy") \
      claude --dangerously-skip-permissions "$@"
  else
    _safe_agent_session claude --dangerously-skip-permissions "$@"
  fi
}
safe-codex()  { _safe_agent_session codex "$@" }
safe-pi()     { _safe_agent_session pi "$@" }
safe-omp()    { _safe_agent_session omp "$@" }
safe-opencode() { _safe_agent_session opencode "$@" }

safe-antigravity() {
  local root="$HOME/.t3/tools/antigravity-acp/darwin-arm64" release exe
  release=$(/usr/bin/plutil -extract releaseId raw -o - "$root/active.json") || return 1
  exe="$root/versions/$release/antigravity"
  [[ "$release" =~ '^[a-f0-9]{64}$' && -f "$exe" && -x "$exe" && -O "$exe" &&
     "${exe:A}" == "$exe" ]] || {
    print -u2 'Safehouse: missing or invalid T3 Antigravity release'
    return 1
  }
  _safe_agent_session "$exe" "$@"
}

# pi and omp default to sandboxed execution. Aliases expand only
# in interactive shells / sourced rc files — scripts that invoke
# `pi` / `omp` directly bypass this, which is the desired behavior
# (script authors opt in to the safe- prefix explicitly when they
# need it).
alias pi=safe-pi
alias omp=safe-omp
