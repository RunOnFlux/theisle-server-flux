#!/bin/bash
# Shared helpers for The Isle image.
#
# SOURCING THIS FILE MUST STAY SIDE-EFFECT FREE: tests/test-flux.sh sources it directly and
# calls the functions with made-up inputs. Everything that decides something takes its inputs
# as arguments, so the decision can be tested without a server, Steam or Docker.

# ---------------------------------------------------------------------------------------------
# Paths. Two volumes: the install (SteamCMD's, disposable, local to the node) and the data (the
# server's -datapath and ours). The data is the only thing that has to survive.
# ---------------------------------------------------------------------------------------------
FLUX_SERVER_DIR="${FLUX_SERVER_DIR:-/mnt/isle/server}"
FLUX_DATA_DIR="${FLUX_DATA_DIR:-/mnt/isle/data}"
FLUX_STATE_DIR="${FLUX_STATE_DIR:-${FLUX_DATA_DIR}/flux}"
# flux.log is on a LOCAL volume, never a synced one: it is written on every line, and on a synced
# volume that would be constant Syncthing traffic. One rotated copy (flux.log.1).
FLUX_LOG_DIR="${FLUX_LOG_DIR:-${FLUX_SERVER_DIR}/flux-logs}"
FLUX_LOG="${FLUX_LOG-${FLUX_LOG_DIR}/flux.log}"
FLUX_GAME_LOG_DIR="${FLUX_GAME_LOG_DIR:-${FLUX_LOG_DIR}/game}"
FLUX_LOG_MAX_BYTES="${FLUX_LOG_MAX_BYTES:-5242880}"
FLUX_BACKUP_DIR="${FLUX_BACKUP_DIR:-${FLUX_STATE_DIR}/backups}"
FLUX_STEAM_APP="${FLUX_STEAM_APP:-412680}"
FLUX_STEAM_BRANCH="${FLUX_STEAM_BRANCH:-evrima}"
FLUX_GAME_BINARY="${FLUX_GAME_BINARY:-TheIsle/Binaries/Linux/TheIsleServer-Linux-Shipping}"
# SteamCMD's own folder (the supervisor runs as root, so /root/.local/share/Steam). logs/content_log.txt
# says why an update job failed where its console does not; depotcache/ holds the manifest of each
# installed depot build, which SteamCMD needs to update from that build (flux_link_depotcache).
FLUX_STEAM_HOME="${FLUX_STEAM_HOME:-${HOME:-/root}/.local/share/Steam}"
FLUX_STEAM_CONTENT_LOG="${FLUX_STEAM_CONTENT_LOG:-${FLUX_STEAM_HOME}/logs/content_log.txt}"
FLUX_RESTART_MARKER="${FLUX_RESTART_MARKER:-/tmp/flux-restart-requested}"
# The server runs as this user, never root (Unreal refuses root).
FLUX_UID="${FLUX_UID:-1000}"

# One line, to the container's output and (when FLUX_LOG is set) to flux.log, rotated at
# FLUX_LOG_MAX_BYTES (the old file becomes flux.log.1).
flux_log_raw() {
  printf '%s\n' "$1"
  if [ -n "${FLUX_LOG}" ] && mkdir -p "$(dirname "${FLUX_LOG}")" 2>/dev/null; then
    printf '%s\n' "$1" >>"${FLUX_LOG}" 2>/dev/null || return 0
    flux_rotate_log "${FLUX_LOG}" "${FLUX_LOG_MAX_BYTES}"
  fi
  return 0
}

flux_log() {
  flux_log_raw "$(date -u '+%Y-%m-%dT%H:%M:%SZ') [flux] $*"
}

# Moves $1 to $1.1 (replacing the previous one) once it is larger than $2 bytes.
flux_rotate_log() {
  local size
  size="$(stat -c %s "$1" 2>/dev/null || echo 0)"
  if [ "${size}" -gt "$2" ] 2>/dev/null; then
    mv -f "$1" "$1.1" 2>/dev/null
  fi
  return 0
}

# The start-up banner, through the normal log path (docker logs, the panel's log). ASCII only.
# $1 = the game's name.
flux_banner() {
  local rule='====================================================================='
  flux_log_raw "${rule}"
  flux_log_raw " $1 server image by FluxCloud - https://runonflux.com"
  flux_log_raw " Host this and 30+ other games in one click: https://runonflux.com/games"
  flux_log_raw "${rule}"
}

# Once per start: a flux.log an older image left on the synced data volume ($@) is appended to
# the new one and deleted there, so Syncthing stops carrying it.
flux_log_migrate() {
  local old
  [ -n "${FLUX_LOG}" ] || return 0
  for old in "$@"; do
    [ -f "${old}" ] && [ "${old}" != "${FLUX_LOG}" ] || continue
    mkdir -p "$(dirname "${FLUX_LOG}")" 2>/dev/null
    if [ -s "${old}" ]; then
      cat "${old}" >>"${FLUX_LOG}" 2>/dev/null || continue
    fi
    rm -f "${old}" "${old}.tmp"
  done
  return 0
}

# The game's own log folder, Saved/Logs, is a link to the local install volume: Saved/ is synced
# to the standby, and Syncthing rewrote the whole TheIsle.log there every time the game appended
# to it. $1 = the Saved directory, $2 = where the logs live. A folder an older image made is
# moved across first; if that fails it stays where it is. Called before every start, since a
# restore swaps Saved/ out.
flux_logs_off_sync() {
  local link="$1/Logs" target="$2" aside old rc=0
  mkdir -p "${target}" "$(dirname "${link}")" || return 1
  if [ -d "${link}" ] && [ ! -L "${link}" ]; then
    [ ! "${link}" -ef "${target}" ] || return 1
    aside="$(mktemp -u "${link}.old-flux-XXXXXX")"
    mv -T "${link}" "${aside}" || return 1
  fi
  [ "$(readlink "${link}")" = "${target}" ] || ln -sfn "${target}" "${link}" || return 1
  # What was set aside moves over now, or on a later start when there is room.
  for old in "${link}".old-flux-??????; do
    [ -d "${old}" ] && [ ! -L "${old}" ] || continue
    if flux_move_logs "${old}" "${target}"; then
      rm -rf "${old}" || rc=1
    else
      rc=1
    fi
  done
  return "${rc}"
}

# IslePilot writes its logs beside the path it was loaded from, $1 = flux/islepilot on the synced
# volume. Each becomes a link into $2, on the local volume; a real file is set aside, linked, and
# moved over (now, or on a later start when there is room). The key and config stay where they are.
flux_islepilot_logs() {
  local dir="$1" target="$2" f name rc=0
  mkdir -p "${target}" || return 1
  for f in "${dir}"/*.log "${dir}"/*.jsonl; do
    [ -f "${f}" ] && [ ! -L "${f}" ] || continue
    mv -f "${f}" "$(mktemp -u "${f}.old-flux-XXXXXX")" || return 1
  done
  for name in islepilot-plugin.log islepilot-moverec.jsonl; do
    [ -L "${dir}/${name}" ] || ln -s "${target}/${name}" "${dir}/${name}" || rc=1
  done
  for f in "${dir}"/*.log.old-flux-?????? "${dir}"/*.jsonl.old-flux-??????; do
    [ -f "${f}" ] || continue
    name="${f##*/}" && name="${name%.old-flux-*}"
    [ -L "${dir}/${name}" ] || ln -s "${target}/${name}" "${dir}/${name}" || rc=1
    flux_move_log "${f}" "${target}/${name}" || rc=1
  done
  return "${rc}"
}

# Keeps the last $2 lines of $1. Checked cheaply first: most calls change nothing.
flux_trim_file() {
  local file="$1" max="$2" lines
  lines="$(wc -l <"${file}" 2>/dev/null || echo 0)"
  if [ "${lines}" -gt $((max + max / 10)) ]; then
    tail -n "${max}" "${file}" >"${file}.tmp" 2>/dev/null && mv "${file}.tmp" "${file}"
  fi
}

flux_truthy() {
  case "${1,,}" in
    1 | true | yes | on) return 0 ;;
    *) return 1 ;;
  esac
}

# $1 = a port as given, $2 = the default. Prints it, or returns 1 for a value that is not one.
flux_valid_port() {
  local value="${1:-$2}"
  [[ "${value}" =~ ^[0-9]{1,5}$ ]] || return 1
  value=$((10#${value}))
  [ "${value}" -ge 1024 ] && [ "${value}" -le 65535 ] || return 1
  printf '%s' "${value}"
}

# ---------------------------------------------------------------------------------------------
# The supervisor's restart budget: a server that keeps dying is not fixed by restarting it in
# the same container forever.
# ---------------------------------------------------------------------------------------------

# $1 = now (epoch seconds), $2 = window in seconds, $3.. = the times of earlier restarts.
# Prints the restarts that are still inside the window, space separated.
flux_restarts_in_window() {
  local now="$1" window="$2" t kept=()
  shift 2
  for t in "$@"; do
    [ "${t}" -gt $((now - window)) ] && kept+=("${t}")
  done
  printf '%s' "${kept[*]}"
}

# $1 = why the last generation ended. A restart the supervisor planned (a game update, the
# daily restart, one the panel asked for) is the plan working, not a crash.
flux_restart_counts() {
  case "$1" in
    planned* | requested*) return 1 ;;
    *) return 0 ;;
  esac
}

# ---------------------------------------------------------------------------------------------
# The daily restart. Players are warned through RCON announcements first.
# ---------------------------------------------------------------------------------------------

# $1 = ISLE_RESTART_TIME as given. Prints HH:MM (in TZ), or "" when off. Returns 1 for a value that
# is not a time.
flux_restart_time() {
  local value="${1-}" h m
  case "${value,,}" in
    "" | off | none | false | 0) printf ''; return 0 ;;
  esac
  [[ "${value}" =~ ^([0-9]{1,2}):([0-9]{2})$ ]] || return 1
  h=$((10#${BASH_REMATCH[1]})) m=$((10#${BASH_REMATCH[2]}))
  [ "${h}" -le 23 ] && [ "${m}" -le 59 ] || return 1
  printf '%02d:%02d' "${h}" "${m}"
}

# $1 = now (epoch seconds), $2 = HH:MM in the container's time zone (TZ; UTC when unset). Prints
# the epoch of the next time it is $2: today when that is still ahead, tomorrow otherwise. Through
# `date`, so a daylight-saving change is the zone's, not an hour off.
flux_next_daily() {
  local now="$1" at
  at="$(date -d "$(date -d "@${now}" +%F) $2" +%s 2>/dev/null)" || return 1
  if [ "${at}" -le "${now}" ]; then
    at="$(date -d "$(date -d "@$((now + 86400))" +%F) $2" +%s 2>/dev/null)" || return 1
  fi
  printf '%s' "${at}"
}

# ---------------------------------------------------------------------------------------------
# Rotation of the game logs and the backups.
# ---------------------------------------------------------------------------------------------

# $1 = number to keep, then the files NEWEST FIRST. Prints the ones to delete.
flux_files_to_prune() {
  local keep="$1" i=0 f
  shift
  for f in "$@"; do
    i=$((i + 1))
    [ "${i}" -gt "${keep}" ] && printf '%s\n' "${f}"
  done
  return 0
}

# $1 = directory, $2 = glob, $3 = number to keep.
flux_prune() {
  local f files=()
  # shellcheck disable=SC2012,SC2086  # $2 is a glob on purpose; names are ours, no spaces
  mapfile -t files < <(ls -t "$1"/$2 2>/dev/null)
  while IFS= read -r f; do
    [ -n "${f}" ] && rm -f "${f}"
  done < <(flux_files_to_prune "$3" "${files[@]}")
}

# ---------------------------------------------------------------------------------------------
# Steam builds: an outdated server refuses players on the new client, so a new build means a
# restart (onto it). SteamCMD's own "up to date" check is not trusted: the installed buildid
# (appmanifest) is compared with the public branch's (app_info).
# ---------------------------------------------------------------------------------------------

# $1 = an appmanifest_<app>.acf. Prints its buildid.
flux_installed_build() {
  [ -f "$1" ] || return 0
  awk -F'"' '$2 == "buildid" { print $4; exit }' "$1"
}

# $1 = SteamCMD's depotcache path, $2 = a folder on the install volume. Makes $1 a link to $2, keeping
# what $1 already held. SteamCMD updates an installed build from that build's depot manifest; when the
# manifest is not in its depotcache it asks Steam for it, and Steam refuses an anonymous login every
# manifest but the public branch's current one. The cache therefore lives as long as the install it
# describes, not as long as the container.
flux_link_depotcache() {
  mkdir -p "$2" || return 1
  [ -L "$1" ] && [ "$(readlink "$1")" = "$2" ] && return 0
  if [ -d "$1" ] && [ ! -L "$1" ]; then
    cp -pR "$1"/. "$2"/ || return 1
    rm -rf "$1"
  fi
  mkdir -p "$(dirname "$1")" && ln -sfn "$2" "$1"
}

# $1 = a file. Prints its size in bytes, 0 when it does not exist.
flux_file_size() {
  if [ -f "$1" ]; then wc -c <"$1" | tr -d ' '; else echo 0; fi
}

# stdin = lines of SteamCMD's content log, $1 = the app. True when Steam refused the request code
# for one of the app's depot manifests: the installed build's manifest is not in the depotcache, so
# no update can succeed while appmanifest_<app>.acf names that build.
flux_manifest_denied() {
  awk -v app="BYldRequestDepotManifest(App: $1," '
    index($0, app) && index($0, "Failed to get manifest request code, '"'"'Access Denied'"'"'") { found = 1 }
    END { exit !found }
  '
}

# stdin = steamcmd +app_info_print output. Prints the public branch's buildid.
# $1 = the branch (default public).
flux_public_build() {
  awk -v want="\"${1:-public}\"" '
    /"branches"/ { inb = 1 }
    inb && $1 == want { inp = 1 }
    inp && /"buildid"/ { gsub(/"/, "", $2); print $2; exit }
  '
}

flux_game_pid() {
  pgrep -f 'TheIsleServer-Linux-Shipping TheIsle ' 2>/dev/null | head -1
}

# ---------------------------------------------------------------------------------------------
# IslePilot (islepilot.eu): a third party's plugin inside the game process, when the owner turns
# it on. It can end the server itself: a graceful stop asked from its panel (a restart or a
# schedule there), or exit 90 when its anti-crash decides the heap is corrupt. Both are told
# apart from a plain crash by its own log.
# ---------------------------------------------------------------------------------------------

# $1 = the server's exit code; stdin = IslePilot's log lines from this generation. Prints why the
# server ended when IslePilot ended it, nothing otherwise. A stop IslePilot was asked for from its
# panel is "requested:" (not a crash); its anti-crash exit is not, so a loop of them still ends the
# container. "launcher/signal" is the plugin seeing our own SIGTERM.
flux_islepilot_reason() {
  awk -v rc="$1" '
    /ANTI-CRASH/ { crash = 1 }
    /\[shutdown\] graceful stop requested by / { by = $0; sub(/.*graceful stop requested by /, "", by) }
    END {
      if (by != "" && by !~ /^launcher\/signal/) { print "requested: from IslePilot (" by ")"; exit }
      if (crash || rc == 90) print "IslePilot restarted the server after a crash it caught (exit " rc ")"
    }'
}

# $1 = a file holding "<sha256>  <name>" or just "<sha256>", $2 = the file it describes. True when
# they match.
flux_sha256_matches() {
  local want got
  want="$(awk 'NR == 1 { print tolower($1) }' "$1" 2>/dev/null)"
  [[ "${want}" =~ ^[0-9a-f]{64}$ ]] || return 1
  got="$(sha256sum "$2" 2>/dev/null | awk '{ print $1 }')"
  [ "${want}" = "${got}" ]
}

# Moves one log file off the synced volume. The copy goes under a temporary name and only a whole
# one takes the real name, so the original is never deleted on a partial copy; nothing is copied
# without room for it (and FLUX_MOVE_SPARE_KB to spare), so a migration cannot fill the volume the
# game saves to. A newer file already at $2 keeps its name. $1 = the file, $2 = where it goes.
flux_move_log() {
  local src="$1" dst="$2" part="$2.part" need avail
  [ ! "${src}" -ef "${dst}" ] || return 1
  # Copied and then not removable (root-owned, moving as the game user) would be copied again on
  # every start: left until ownership is fixed.
  [ -w "$(dirname "${src}")" ] || return 1
  # An older file (a restore) does not take a newer one's name: it is kept beside it.
  if [ -e "${dst}" ] && [ "${dst}" -nt "${src}" ]; then
    dst="${dst}.prev"
    part="${dst}.part"
  fi
  mkdir -p "$(dirname "${dst}")" || return 1
  need=$((($(stat -c %s "${src}") + 1023) / 1024))
  avail="$(df -Pk "$(dirname "${dst}")" | awk 'NR == 2 {print $4}')"
  [ "${avail:-0}" -gt $((need + ${FLUX_MOVE_SPARE_KB:-65536})) ] || return 1
  if cp -p "${src}" "${part}" && { [ ! -e "${dst}" ] || mv --backup=numbered "${dst}" "${dst}.prev"; } && mv -f "${part}" "${dst}"; then
    rm -f "${src}"
  else
    rm -f "${part}"
    return 1
  fi
}

# Every file of the log folder $1 into $2, one at a time (flux_move_log). Stops at the first that
# cannot move: it and the rest stay where they are.
flux_move_logs() {
  local f left
  [ ! "$1" -ef "$2" ] || return 1
  while IFS= read -r -d '' f; do
    flux_move_log "${f}" "$2/${f#"$1"/}" || return 1
  done < <(find "$1" -type f -print0)
  # The caller deletes the folder: only when a listing that worked finds nothing left in it.
  left="$(find "$1" -type f -print -quit)" || return 1
  [ -z "${left}" ]
}
