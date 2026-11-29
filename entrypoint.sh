#!/bin/sh
set -eu

# shellcheck source=common.sh
. "${PCLOUDCC_LIB:-/usr/local/lib/pcloudcc/common.sh}"

# ============================================================================
# Defaults
# ============================================================================
: "${PCLOUD_USER:=}"
: "${PCLOUD_PASSWORD:=}"
: "${PCLOUD_PASSWORD_FILE:=}"
: "${PCLOUD_2FA:=}"
: "${PCLOUD_TOTP_SECRET:=}"
: "${PCLOUD_TOTP_SECRET_FILE:=}"
: "${PCLOUD_CRYPT:=}"
: "${PCLOUD_CRYPT_FILE:=}"
: "${PCLOUD_MOUNT:=/pcloud}"
: "${MOUNT_TIMEOUT:=60}"
# Passed to pcloudcc only when set; empty keeps pcloudcc's own defaults.
: "${PCLOUD_CACHE_SIZE:=}"
: "${PCLOUD_LOG_LEVEL:=}"
: "${PCLOUD_FUSE_OPTS:=}"
# Deprecated: ENABLE_BINDFS=1 is translated by apply_bindfs_compat().
: "${ENABLE_BINDFS:=0}"
: "${BINDFS_TARGET:=/pcloud}"
: "${UID:=1000}"
: "${GID:=1000}"

PCLOUD_PID=""
# Set while the first-time login's output is being captured; see
# start_login_capture().
LOGIN_LOG=""
LOGIN_LOG_PID=""
LOGIN_FATAL_RE=""

# ============================================================================
# Process / mount helpers
# ============================================================================

# fusermount3 is the upstream libfuse name; Debian also ships `fusermount`.
# Fall back to umount (we run as root with CAP_SYS_ADMIN).
FUSERMOUNT=""
resolve_fusermount() {
  [ -z "${FUSERMOUNT}" ] || return 0
  for _cmd in fusermount3 fusermount; do
    if command -v "${_cmd}" >/dev/null 2>&1; then
      FUSERMOUNT="${_cmd}"
      return 0
    fi
  done
  FUSERMOUNT="umount"
}

# Unmounts $1 once: the FUSE helper first, then a lazy unmount when the mount
# is busy or its server is already gone. Returns 0 only when one of them
# reported success, so callers can tell "nothing left to do" from "cannot".
unmount_once() {
  resolve_fusermount
  if [ "${FUSERMOUNT}" = "umount" ]; then
    umount "$1" 2>/dev/null || umount -l "$1" 2>/dev/null
  else
    "${FUSERMOUNT}" -u "$1" 2>/dev/null \
      || "${FUSERMOUNT}" -u -z "$1" 2>/dev/null \
      || umount -l "$1" 2>/dev/null
  fi
}

# Unmounts $1, falling back to a lazy unmount when it is busy, and warns if
# the mount is still there afterwards. No-op when nothing is mounted. A mount
# whose server is already gone is not seen here (`mountpoint` needs a stat
# that ENOTCONN denies) - clear_stale_mount() handles that case.
fuse_unmount() {
  _mnt="$1"
  mountpoint -q "${_mnt}" 2>/dev/null || return 0
  unmount_once "${_mnt}" || true
  if mountpoint -q "${_mnt}" 2>/dev/null; then
    echo "WARNING: could not unmount '${_mnt}' - it may be left stale on the host" >&2
  fi
}

# Clears a stale FUSE mount at $1, left behind when an earlier container was
# killed instead of stopped (SIGKILL after the grace period, host reboot,
# power loss, firmware update): the mount entry survives while its pcloudcc
# is gone, every stat() on the path fails with ENOTCONN, and pcloudcc then
# refuses to mount there - see psync_fuse_get_mountpoint() upstream. Each
# unclean start can stack another dead mount on the same path, so unmount
# until the path is reachable again. The mount is shared with the host (the
# `:rshared` bind mount), so this clears the host's entry as well.
# Prints a diagnosis and returns 1 when the path stays unreachable.
clear_stale_mount() {
  _mnt="$1"
  mount_is_stale "${_mnt}" || return 0

  echo "NOTICE: '${_mnt}' holds a stale FUSE mount (ENOTCONN, 'Transport endpoint is" >&2
  echo "        not connected') from an earlier unclean shutdown. Clearing it." >&2

  _cleared=0
  while [ "${_cleared}" -lt 10 ]; do
    unmount_once "${_mnt}" || break
    _cleared=$((_cleared + 1))
    mount_is_stale "${_mnt}" || break
  done

  if mount_is_stale "${_mnt}"; then
    echo "ERROR: '${_mnt}' is still unreachable after ${_cleared} unmount(s)." >&2
    echo "       Stop this container and clear it on the host:" >&2
    echo "         fusermount3 -u '${_mnt}' || umount -l '${_mnt}'" >&2
    echo "       Repeat until 'ls -ld' on the path succeeds - unclean restarts can" >&2
    echo "       stack several dead mounts on one path." >&2
    unset _cleared
    return 1
  fi

  echo "Cleared stale FUSE mount at '${_mnt}' (${_cleared} unmount(s))."
  unset _cleared
}

# Waits up to $2 seconds for pid $1 to exit. Returns 0 if it did, 1 on timeout.
wait_for_exit() {
  _pid="$1"
  _secs="$2"
  while [ "${_secs}" -gt 0 ]; do
    kill -0 "${_pid}" 2>/dev/null || return 0
    _secs=$((_secs - 1))
    sleep 1
  done
  ! kill -0 "${_pid}" 2>/dev/null
}

wait_for_mount() {
  echo "[$2] Waiting for mount at $1 (timeout: ${MOUNT_TIMEOUT}s)..."
  _elapsed=0
  until mount_ready "$1"; do
    _elapsed=$((_elapsed + 2))
    if [ "${_elapsed}" -ge "${MOUNT_TIMEOUT}" ]; then
      echo "ERROR: [$2] Mount at $1 did not become ready within ${MOUNT_TIMEOUT}s" >&2
      return 1
    fi
    sleep 2
  done
  echo "[$2] Mount ready."
}

# ============================================================================
# Validation
# ============================================================================

die() {
  echo "ERROR: $*" >&2
  exit 1
}

validate_inputs() {
  [ -n "${PCLOUD_USER}" ] || die "PCLOUD_USER is required"

  case "${UID}" in ''|*[!0-9]*) die "UID must be numeric, got '${UID}'" ;; esac
  case "${GID}" in ''|*[!0-9]*) die "GID must be numeric, got '${GID}'" ;; esac
  case "${MOUNT_TIMEOUT}" in
    ''|*[!0-9]*) die "MOUNT_TIMEOUT must be numeric (seconds), got '${MOUNT_TIMEOUT}'" ;;
  esac

  # pcloudcc rejects values outside 1..1024 only after it has started.
  case "${PCLOUD_CACHE_SIZE}" in
    '') ;;
    *[!0-9]*) die "PCLOUD_CACHE_SIZE must be numeric (GB), got '${PCLOUD_CACHE_SIZE}'" ;;
    *)
      if [ "${PCLOUD_CACHE_SIZE}" -lt 1 ] || [ "${PCLOUD_CACHE_SIZE}" -gt 1024 ]; then
        die "PCLOUD_CACHE_SIZE must be between 1 and 1024 (GB), got '${PCLOUD_CACHE_SIZE}'"
      fi ;;
  esac
  case "${PCLOUD_LOG_LEVEL}" in
    ''|NONE|ERROR|WARNING|INFO|NOTICE|DEBUG) ;;
    *) die "PCLOUD_LOG_LEVEL must be one of NONE, ERROR, WARNING, INFO, NOTICE, DEBUG; got '${PCLOUD_LOG_LEVEL}'" ;;
  esac
  # One argv element, so nothing to inject into; restricting the characters
  # keeps a stray space from being misread as a separate argument.
  case "${PCLOUD_FUSE_OPTS}" in
    *[!a-zA-Z0-9_,=./-]*) die "PCLOUD_FUSE_OPTS contains invalid characters, got '${PCLOUD_FUSE_OPTS}'" ;;
  esac

  validate_mount_path PCLOUD_MOUNT "${PCLOUD_MOUNT}" || exit 1
  if [ "${ENABLE_BINDFS}" = "1" ]; then
    validate_mount_path BINDFS_TARGET "${BINDFS_TARGET}" || exit 1
  fi

  # USER/GROUP only fed the removed `chown -R` of the mount point.
  if [ -n "${GROUP:-}" ]; then
    echo "NOTICE: GROUP (and USER) are no longer used and can be removed;" >&2
    echo "        set ownership with PCLOUD_FUSE_OPTS=uid=...,gid=... instead." >&2
  fi
}

# ============================================================================
# Secrets
# ============================================================================

# Reads a secret into <value_var>. Source, highest priority first:
#   1. the file named by <file_var> (e.g. PCLOUD_PASSWORD_FILE)
#   2. ${PCLOUD_SECRETS_DIR}/<secret_name>, if it exists (Compose/Swarm secret)
#   3. the plain environment variable <value_var>
# Aborts when a file is configured but unreadable.
load_secret_file() {
  _value_var="$1"
  _file_var="$2"
  _default_file="${PCLOUD_SECRETS_DIR}/$3"
  eval "_file=\${${_file_var}}"
  eval "_env_value=\${${_value_var}}"

  # Environment variables stay visible in `docker inspect` and in PID 1's
  # environment for the container's lifetime, whatever this script unsets.
  if [ -n "${_env_value}" ]; then
    echo "NOTICE: ${_value_var} is set as an environment variable and stays readable via" >&2
    echo "        'docker inspect'. Prefer a secret file: ${_default_file} or ${_file_var}." >&2
  fi
  unset _env_value

  if [ -z "${_file}" ] && [ -e "${_default_file}" ]; then
    _file="${_default_file}"
  fi
  [ -n "${_file}" ] || return 0
  [ -r "${_file}" ] || die "secret file '${_file}' for ${_value_var} is not readable"
  eval "${_value_var}=\$(cat \"\${_file}\")"
}

# Secrets from the environment arrive exported, so every child process would
# inherit them in /proc/<pid>/environ. Re-create them as unexported shell
# variables: this script keeps the values, children no longer see them.
unexport_secrets() {
  for _var in PCLOUD_PASSWORD PCLOUD_TOTP_SECRET PCLOUD_CRYPT PCLOUD_2FA; do
    eval "_val=\${${_var}}"
    unset "${_var}"
    eval "${_var}=\${_val}"
  done
  unset _var _val
}

load_secrets() {
  load_secret_file PCLOUD_CRYPT       PCLOUD_CRYPT_FILE       pcloud_crypt
  load_secret_file PCLOUD_PASSWORD    PCLOUD_PASSWORD_FILE    pcloud_password
  load_secret_file PCLOUD_TOTP_SECRET PCLOUD_TOTP_SECRET_FILE pcloud_totp_secret
  unexport_secrets

  # Base32 is paste-friendly with spaces; oathtool is not.
  if [ -n "${PCLOUD_TOTP_SECRET}" ]; then
    PCLOUD_TOTP_SECRET="$(printf '%s' "${PCLOUD_TOTP_SECRET}" | tr -d '[:space:]')"
  fi
}

# Names the login method this image was built with. Without it, the only way
# to tell is to find "got digest" in pcloudcc's debug.log - which cost two
# rounds of debugging once already, because a build argument that never
# reached the build looks exactly like a workaround that does not help.
#
# A missing marker means an image built before the marker existed, i.e. before
# the default flipped: those are digest builds.
log_login_method() {
  if [ "$(cat "${PCLOUD_LOGIN_METHOD_FILE}" 2>/dev/null)" = "plain" ]; then
    echo "Login method: plain (the default; pCloud no longer accepts digest authentication)"
  else
    echo "WARNING: this image was built with PCLOUDCC_PLAIN_LOGIN=0, so pcloudcc tries" >&2
    echo "         pCloud's digest login first - and pCloud has retired it. Correct" >&2
    echo "         credentials are reported as BAD_LOGIN_DATA, which is not what it" >&2
    echo "         looks like. Rebuild with the default (PCLOUDCC_PLAIN_LOGIN=1) or" >&2
    echo "         pull a current image. See Troubleshooting in README.md." >&2
    echo "Login method: digest (upstream default, refused by pCloud)"
  fi
}

log_provided_secrets() {
  [ -n "${PCLOUD_2FA}" ]          && echo "2FA code: provided"
  [ -n "${PCLOUD_TOTP_SECRET}" ]  && echo "TOTP secret: provided (codes generated automatically)"
  [ -n "${PCLOUD_PASSWORD}" ]     && echo "Account password: provided"
  return 0
}

# Prints a 6-digit 2FA code: generated from PCLOUD_TOTP_SECRET, or PCLOUD_2FA
# as given. Prints nothing when neither is set. Returns 1 only on failure.
compute_tfa_code() {
  _code=""
  if [ -n "${PCLOUD_TOTP_SECRET}" ]; then
    if ! command -v oathtool >/dev/null 2>&1; then
      echo "ERROR: PCLOUD_TOTP_SECRET set but 'oathtool' is not installed" >&2
      return 1
    fi
    # Via stdin so the secret never shows up in /proc/<pid>/cmdline.
    if ! _code="$(printf '%s' "${PCLOUD_TOTP_SECRET}" | oathtool --totp -b - 2>/dev/null)"; then
      echo "ERROR: failed to generate TOTP code (invalid base32 secret?)" >&2
      return 1
    fi
  elif [ -n "${PCLOUD_2FA}" ]; then
    _code="${PCLOUD_2FA}"
  fi
  printf '%s' "${_code}"
}

# ============================================================================
# Mount configuration
# ============================================================================

# Deprecated ENABLE_BINDFS=1: bindfs used to re-export the mount at
# BINDFS_TARGET with ownership rewritten to UID:GID. The same result now comes
# from pcloudcc's own mount: mount at BINDFS_TARGET and add
# uid=,gid=,allow_other,default_permissions. Options already present in
# PCLOUD_FUSE_OPTS win per key.
apply_bindfs_compat() {
  [ "${ENABLE_BINDFS}" = "1" ] || return 0

  PCLOUD_MOUNT="${BINDFS_TARGET}"
  fuse_opt_present uid                 || fuse_opt_append "uid=${UID}"
  fuse_opt_present gid                 || fuse_opt_append "gid=${GID}"
  fuse_opt_present allow_other         || fuse_opt_append "allow_other"
  fuse_opt_present default_permissions || fuse_opt_append "default_permissions"

  echo "NOTICE: ENABLE_BINDFS=1 is deprecated - bindfs is no longer part of this image." >&2
  echo "        Mounting pcloudcc at BINDFS_TARGET ('${BINDFS_TARGET}') with" >&2
  echo "        --fuse-opts '${PCLOUD_FUSE_OPTS}' instead." >&2
  echo "        Set PCLOUD_MOUNT and PCLOUD_FUSE_OPTS directly to silence this." >&2
}

# allow_other lets every uid reach the mount; only default_permissions makes
# the kernel enforce the reported ownership and modes. pcloudcc does no access
# checks itself (no `access` handler; its permission checks are per pCloud
# account, not per local user), so allow_other alone gives every local account
# on the host full read/write on the whole pCloud account.
warn_unenforced_mount() {
  fuse_opt_present allow_other || return 0
  fuse_opt_present default_permissions && return 0

  echo "WARNING: PCLOUD_FUSE_OPTS enables 'allow_other' without 'default_permissions'." >&2
  echo "         pcloudcc performs no access checks of its own, so every uid that can" >&2
  echo "         reach '${PCLOUD_MOUNT}' gets full read/write access to your pCloud" >&2
  echo "         account, including the unlocked Crypto Folder. Add" >&2
  echo "         'default_permissions' unless that is what you want." >&2
}

# /pcloud_internal was the default mount point while bindfs existed. A host
# bind mount still pointing there would stay empty without any error.
warn_legacy_mount_point() {
  _legacy="/pcloud_internal"
  [ "${PCLOUD_MOUNT}" != "${_legacy}" ] || return 0
  mountpoint -q "${_legacy}" 2>/dev/null || return 0

  echo "WARNING: something is still mounted at '${_legacy}', but pcloudcc mounts at" >&2
  echo "         '${PCLOUD_MOUNT}'. If that is your host bind mount, repoint it at" >&2
  echo "         '${PCLOUD_MOUNT}' or set PCLOUD_MOUNT=${_legacy}." >&2
}

# Ownership of the directory itself does not matter: the FUSE mount hides it
# and reports its own (see PCLOUD_FUSE_OPTS uid=/gid=). It only has to exist.
prepare_mount_point() {
  _err=$(mkdir -p "${PCLOUD_MOUNT}" 2>&1) && return 0
  echo "ERROR: Cannot create mount point '${PCLOUD_MOUNT}'." >&2
  # mkdir's own message names the reason (read-only filesystem, a stale mount
  # on a parent directory, ...); the generic hint alone has sent people
  # looking at `read_only:` for unrelated failures.
  [ -z "${_err}" ] || printf '%s\n' "${_err}" | sed 's/^/       /' >&2
  echo "       With read_only: true it must be bind-mounted or listed under tmpfs." >&2
  exit 1
}

# ============================================================================
# Login diagnosis
# ============================================================================

# pcloudcc prints every status change to stdout ("status is READY",
# "status is BAD_LOGIN_DATA", ...). Some of those states are dead ends: no
# amount of waiting clears them, because pCloud will keep refusing the same
# credentials. Catching them turns a silent 'did not become ready within
# ${MOUNT_TIMEOUT}s' into the actual reason.
#
# Capturing is confined to the bounded first-time login. The long-running
# daemon writes to the container log directly: scanning its output would mean
# either a pipe this script must keep draining for the container's whole life
# - pcloudcc stalls once a pipe nobody reads fills up - or a capture file in
# tmpfs that grows without bound over the months this container is meant to
# run. warn_if_login_stuck() covers that case instead.
start_login_capture() {
  LOGIN_LOG=$(mktemp) || die "cannot create a temporary file for the login log"
  # Forward the captured output to the container log as it arrives, so the
  # live view in `docker logs` is unchanged.
  tail -f -n +1 "${LOGIN_LOG}" &
  LOGIN_LOG_PID=$!
}

# `tail -f` polls once per second, so it is given a moment to drain what
# pcloudcc wrote last - otherwise the decisive status line is missing from
# `docker logs`, which is the one place an operator will look.
stop_login_capture() {
  [ -n "${LOGIN_LOG_PID}" ] || return 0
  sleep 2
  kill "${LOGIN_LOG_PID}" 2>/dev/null || true
  wait "${LOGIN_LOG_PID}" 2>/dev/null || true
  LOGIN_LOG_PID=""
  rm -f "${LOGIN_LOG}"
  LOGIN_LOG=""
}

# Prints the last dead-end login state seen in the captured output, or nothing.
# ERE via grep: BusyBox sed does not reliably support \| alternation.
login_failure_status() {
  [ -n "${LOGIN_LOG}" ] || return 0
  grep -oE "status is (${LOGIN_FATAL_RE})" "${LOGIN_LOG}" 2>/dev/null \
    | tail -n 1 | sed 's/^status is //'
}

# Explains $1, one of the status words from status2string() in upstream's
# pclsync_lib.cpp. ACCOUT_EXPIRED is upstream's spelling (sic); the corrected
# one is matched too in case that typo is ever fixed.
explain_login_failure() {
  echo "ERROR: pCloud refused the login - pcloudcc reports $1." >&2
  case "$1" in
    BAD_LOGIN_DATA)
      echo "       pCloud answered API error 2000 ('Log in failed'), which means the" >&2
      echo "       account e-mail and the password were rejected as a pair:" >&2
      echo "         - the password is wrong or has been changed, or" >&2
      echo "         - PCLOUD_USER is not the account's e-mail address. A wrong" >&2
      echo "           username produces exactly this same error." >&2
      echo "       2FA is not the cause here: a wrong or expired code reports" >&2
      echo "       BAD_TFA_CODE, and a missing one TFA_REQUIRED." >&2
      echo "       Check the password by signing in at https://my.pcloud.com, then" >&2
      echo "       update PCLOUD_PASSWORD or the pcloud_password secret." >&2
      ;;
    BAD_TFA_CODE)
      echo "       The 2FA code was rejected. With PCLOUD_TOTP_SECRET, check that the" >&2
      echo "       secret is the base32 string pCloud showed when 2FA was enabled, and" >&2
      echo "       that the host clock is accurate - TOTP codes are derived from the" >&2
      echo "       current time, so a drifting clock breaks every code. With a fixed" >&2
      echo "       PCLOUD_2FA code, it has almost certainly expired (~30s of validity);" >&2
      echo "       use PCLOUD_TOTP_SECRET for unattended logins." >&2
      ;;
    TFA_REQUIRED)
      echo "       The account has 2FA enabled, but no code was supplied. Set" >&2
      echo "       PCLOUD_TOTP_SECRET to the base32 secret from pCloud so that codes" >&2
      echo "       are generated on every login." >&2
      ;;
    BAD_LOGIN_TOKEN)
      echo "       The saved authentication token is no longer accepted. Remove the" >&2
      echo "       pconfig volume so the next start logs in with the password again." >&2
      ;;
    USER_MISMATCH)
      echo "       ${PCLOUD_DATA_DB} belongs to a different pCloud account than" >&2
      echo "       PCLOUD_USER ('${PCLOUD_USER}'). Correct PCLOUD_USER, or remove the" >&2
      echo "       pconfig volume to start over." >&2
      ;;
    ACCOUT_EXPIRED|ACCOUNT_EXPIRED)
      echo "       The pCloud subscription has expired; the account cannot be used" >&2
      echo "       until it is renewed." >&2
      ;;
  esac
  echo "       The Troubleshooting section of README.md lists every login state." >&2
}

# A login pCloud will keep refusing: stop pcloudcc and idle instead of
# exiting. Exiting looks tidier but is worse in practice - with
# `restart: unless-stopped` the container would restart in a loop and re-send
# credentials pCloud has already rejected, until its per-IP login rate limit
# trips (API error 4000) on top of the original problem. Idling keeps the
# diagnosis in `docker logs`, and the healthcheck reports unhealthy either way.
abort_login() {
  # pcloudcc first, capture second: it keeps retrying with an empty password
  # twice per second until it is stopped, and stop_login_capture waits two
  # seconds for `tail -f` to drain. Draining first would send another handful
  # of rejected logins - the very thing this function exists to prevent. The
  # drain still gets its full window, on a file that is complete by then.
  stop_pcloudcc
  stop_login_capture
  echo "Not retrying, so the rejected credentials are not sent in a restart loop." >&2
  echo "Fix the cause above, then restart the container." >&2
  exec sleep infinity
}

# With saved credentials in data.db the daemon's status cannot be read back
# here (see start_login_capture), so the mount is all there is to go by. When
# it never appears, say what the log above most likely means: pcloudcc asks
# for a password on stdin, which is /dev/null here, so a rejected login turns
# into an endless retry with an empty password rather than an error.
warn_if_login_stuck() {
  _elapsed=0
  until mount_ready "${PCLOUD_MOUNT}"; do
    kill -0 "${PCLOUD_PID}" 2>/dev/null || return 0
    _elapsed=$((_elapsed + 2))
    if [ "${_elapsed}" -ge "${MOUNT_TIMEOUT}" ]; then
      echo "WARNING: pcloudcc has not mounted '${PCLOUD_MOUNT}' within ${MOUNT_TIMEOUT}s." >&2
      echo "         If the log above repeats 'Please, enter password' and 'logging in'," >&2
      echo "         pCloud rejected the saved credentials. Look for the last" >&2
      echo "         'status is ...' line before that loop began: BAD_LOGIN_DATA means" >&2
      echo "         the account e-mail and password were refused, BAD_LOGIN_TOKEN that" >&2
      echo "         the saved token was. See Troubleshooting in README.md." >&2
      echo "         PCLOUD_LOG_LEVEL=NOTICE additionally records pCloud's own error" >&2
      echo "         code in ${PCLOUD_DATA_DB%/*}/debug.log." >&2
      return 1
    fi
    sleep 2
  done
  return 0
}

# ============================================================================
# pcloudcc lifecycle
# ============================================================================

# Starts pcloudcc in the background with the common flags plus "$@" and
# records its PID. stdin is /dev/null on purpose: with a non-TTY stdin,
# pcloudcc reads one line from it as a control command instead of starting,
# and an open pipe without data (stdin_open without tty) would block forever.
spawn_pcloudcc() {
  set -- -u "${PCLOUD_USER}" -m "${PCLOUD_MOUNT}" "$@"
  [ -z "${PCLOUD_CACHE_SIZE}" ] || set -- "$@" --cache-size "${PCLOUD_CACHE_SIZE}"
  [ -z "${PCLOUD_LOG_LEVEL}" ]  || set -- "$@" --log-level  "${PCLOUD_LOG_LEVEL}"
  [ -z "${PCLOUD_FUSE_OPTS}" ]  || set -- "$@" --fuse-opts  "${PCLOUD_FUSE_OPTS}"
  # With a capture active the output goes through the file that
  # login_failure_status() reads; a `tail -f` forwards it to the container log.
  if [ -n "${LOGIN_LOG}" ]; then
    pcloudcc "$@" < /dev/null >> "${LOGIN_LOG}" 2>&1 &
  else
    pcloudcc "$@" < /dev/null &
  fi
  PCLOUD_PID=$!
}

start_pcloudcc() {
  echo "Starting pCloud command client"
  spawn_pcloudcc
}

# Stops pcloudcc (TERM, KILL after 10s) and tears down its FUSE mount.
stop_pcloudcc() {
  [ -n "${PCLOUD_PID}" ] || return 0
  if kill -0 "${PCLOUD_PID}" 2>/dev/null; then
    kill -TERM "${PCLOUD_PID}" 2>/dev/null || true
    wait_for_exit "${PCLOUD_PID}" 10 || kill -KILL "${PCLOUD_PID}" 2>/dev/null || true
  fi
  wait "${PCLOUD_PID}" 2>/dev/null || true
  fuse_unmount "${PCLOUD_MOUNT}"
  # A pcloudcc that died on its own leaves the mount in place with no server
  # behind it; clear it so the host is not left with an unreachable directory.
  clear_stale_mount "${PCLOUD_MOUNT}" || true
  PCLOUD_PID=""
}

cleanup() {
  trap - TERM INT EXIT
  echo "Shutting down..."
  if [ -n "${PCLOUD_PID}" ] && kill -0 "${PCLOUD_PID}" 2>/dev/null; then
    echo "Stopping pcloudcc gracefully..."
  fi
  stop_pcloudcc
  # Only ever active when the shutdown lands mid first-time login.
  stop_login_capture
}

# Logs in once with -s (saves credentials to data.db), then restarts pcloudcc
# as a normal daemon: the -s instance does not reliably answer IPC commands
# such as `crypto start`.
first_time_login() {
  if [ -z "${PCLOUD_PASSWORD}" ]; then
    echo "No saved credentials found. Either provide the account password as the"
    echo "pcloud_password secret (and pcloud_totp_secret if 2FA is enabled) for"
    echo "automatic login, or run the following inside the container:"
    echo "  docker exec -it <container> pcloudcc -u ${PCLOUD_USER} -m ${PCLOUD_MOUNT} -p -s"
    if [ -n "${PCLOUD_2FA}" ]; then
      echo "  (2FA is enabled — append '-t <code>' with a fresh code from your authenticator app;"
      echo "   codes expire every ~30s, so don't reuse PCLOUD_2FA here.)"
    fi
    echo "After 'status is READY' appears, press Ctrl+C and restart the container."
    exec sleep infinity
  fi

  echo "No saved credentials found — performing automatic first-time login."
  _tfa_code="$(compute_tfa_code)" || exit 1

  # TFA_REQUIRED is a dead end only when no code was supplied: with one, that
  # status appears for a moment on every successful 2FA login, because
  # pcloudcc sets it before handing the code over.
  LOGIN_FATAL_RE='BAD_LOGIN_DATA|BAD_LOGIN_TOKEN|BAD_TFA_CODE|USER_MISMATCH|ACCOUT_EXPIRED|ACCOUNT_EXPIRED'
  [ -n "${_tfa_code}" ] || LOGIN_FATAL_RE="${LOGIN_FATAL_RE}|TFA_REQUIRED"
  start_login_capture

  # Without -p, pcloudcc reads the password from PCLOUD_ACCOUNT_PASSWORD.
  # Exported for this one process only and removed again right after.
  echo "Starting pCloud command client (first-time login mode)"
  export PCLOUD_ACCOUNT_PASSWORD="${PCLOUD_PASSWORD}"
  if [ -n "${_tfa_code}" ]; then
    spawn_pcloudcc -s -t "${_tfa_code}"
  else
    spawn_pcloudcc -s
  fi
  unset PCLOUD_ACCOUNT_PASSWORD PCLOUD_PASSWORD _tfa_code

  # data.db is NOT a sign of success: pcloudcc creates it early in the login,
  # before pCloud has accepted anything. The populated mount is the first
  # reliable one, so wait for that - while watching for the login states that
  # waiting can never fix.
  echo "[first-login] Waiting for login and mount at ${PCLOUD_MOUNT} (timeout: ${MOUNT_TIMEOUT}s)..."
  _elapsed=0
  until mount_ready "${PCLOUD_MOUNT}"; do
    _status="$(login_failure_status)"
    if [ -n "${_status}" ]; then
      explain_login_failure "${_status}"
      abort_login
    fi
    if ! kill -0 "${PCLOUD_PID}" 2>/dev/null; then
      stop_login_capture
      die "pcloudcc exited during first-time login — check credentials/2FA"
    fi
    _elapsed=$((_elapsed + 2))
    if [ "${_elapsed}" -ge "${MOUNT_TIMEOUT}" ]; then
      stop_login_capture
      kill -TERM "${PCLOUD_PID}" 2>/dev/null || true
      die "first-time login did not complete within ${MOUNT_TIMEOUT}s"
    fi
    sleep 2
  done
  stop_login_capture
  echo "First-time login: mount ready — login successful."
  echo "First-time login: credentials saved to ${PCLOUD_DATA_DB}"

  echo "Restarting pcloudcc in normal mode after first-time login..."
  stop_pcloudcc
  start_pcloudcc
}

# A failed unlock (e.g. wrong password) is logged but keeps pcloudcc running.
unlock_crypto() {
  [ -n "${PCLOUD_CRYPT}" ] || return 0

  echo "Crypto password: provided"
  if ! wait_for_mount "${PCLOUD_MOUNT}" "pcloud"; then
    echo "WARNING: skipping crypto unlock — pcloud mount did not become ready." >&2
    unset PCLOUD_CRYPT
    return 0
  fi

  # `pcloudcc -k` always exits 0, so check the resulting state instead.
  _crypto_log=$(mktemp)
  printf 'crypto start %s\n' "$(prompt_quote "${PCLOUD_CRYPT}")" \
    | pcloudcc -u "${PCLOUD_USER}" -k > "${_crypto_log}" 2>&1 || true
  unset PCLOUD_CRYPT

  # The folder can take a moment to become readable after the RPC returns.
  _waited=0
  _unlocked=0
  while [ "${_waited}" -lt 10 ]; do
    if crypto_unlocked "${PCLOUD_MOUNT}"; then
      _unlocked=1
      break
    fi
    _waited=$((_waited + 1))
    sleep 1
  done

  if [ "${_unlocked}" = "1" ]; then
    echo "Crypto folder unlocked."
  else
    echo "WARNING: crypto folder is still locked after 'crypto start' (wrong password?). pcloudcc keeps running." >&2
    sed 's/^/  pcloudcc: /' "${_crypto_log}" >&2 || true
  fi
  rm -f "${_crypto_log}"
  unset _crypto_log _waited _unlocked
}

# ============================================================================
# Main
# ============================================================================

validate_inputs
apply_bindfs_compat
warn_unenforced_mount
warn_legacy_mount_point
load_secrets
clear_stale_mount "${PCLOUD_MOUNT}" || exit 1
prepare_mount_point
log_login_method
log_provided_secrets

# Set only after validation, so an early error is not followed by a
# misleading "Shutting down...".
trap cleanup TERM INT EXIT

if [ ! -f "${PCLOUD_DATA_DB}" ]; then
  first_time_login
else
  start_pcloudcc
  # Warns only; a slow account must not be mistaken for a broken login.
  warn_if_login_stuck || true
fi

unlock_crypto

# The secrets are not exported (see unexport_secrets); this just tidies up.
unset PCLOUD_2FA PCLOUD_TOTP_SECRET PCLOUD_PASSWORD

wait "${PCLOUD_PID}"
