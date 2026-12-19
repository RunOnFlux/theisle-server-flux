# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A **Docker image repo**, not an application: The Isle (Evrima) dedicated server for Flux,
`runonflux/theisle-server-flux`. steamcmd/steamcmd:ubuntu-24, the game's Linux server, and a
supervisor in bash. Same family as `~/work/corekeeper-server-flux`; read it for the patterns.

PID 1 is `flux-entrypoint.sh`, never the game.

## Commands

```bash
./tests/test-flux.sh
docker build -t theisle-server-flux:local .
./tests/test-image.sh
docker run --rm -v "$PWD:/mnt" -w /mnt koalaman/shellcheck:stable -x scripts/*.sh tests/*.sh tests/image/*.sh
```

A change to what the image does bumps `VERSION` and gets a line under "Versions" in the README.

## Things that will bite you

- **Never publish the RCON port.** It authorises an IP address after one right password, not a
  connection. The hub's exec reaches it on 127.0.0.1.
- **`ServerDetails` (0x12) prints the join password.** Not offered by `flux-isle rcon`.
- **`-beta evrima` always**: the default branch is the 2022 Legacy game, with no Linux server.
- **The EOS dedicated-server client id/secret are required**, or the server never finishes
  starting ("Unable to initialize EOS platform").
- **Not as root.** The server runs as uid 1000 through `setpriv`; Saved/ is chowned every start.
- **The server rewrites Game.ini.** `apply` writes only our keys and keeps every other line.
- **Bans are in hours; 0 expires at once.** `PlayerBans.json` is the server's while it runs:
  unbans are applied before the next start.
- **Readiness = the RCON answering**, not a log line.
- **IslePilot is preloaded into the game's exec only** (`env LD_PRELOAD=...`): its constructor
  starts a thread in anything that loads it. Root here cannot read uid 1000's `/proc/<pid>/maps`
  (no CAP_SYS_PTRACE): read it through `setpriv` as the server user.
- **Steam refuses an anonymous login the manifest of any build but the public one**, and SteamCMD needs the installed
  build's manifest to update from it. So SteamCMD's `depotcache` (`/root/.local/share/Steam`, the supervisor runs as
  root) is a link to `${FLUX_SERVER_DIR}/flux-steam/depotcache`: it lives as long as the install it describes. An update
  that still ends `state is 0x6` is retried once as a new install over the files (the `appmanifest` kept as
  `.pre-fresh`, put back if it does not finish, a stop included; the new install downloads the ~1.5 GB again, so it
  needs that much free on the install volume). `validate` does not help: it starts from the same manifest.
  `update_server` returns 2 for a stop, which `start_generation` passes on (exit 0, "stopped"), never 42.
- **flux.log is local** (`${FLUX_SERVER_DIR}/flux-logs/flux.log`, 5 MB + one `.1`, on the `ml:` mount), never the synced data volume. `flux_log_migrate` moves an older `flux/flux.log` there once. `entrypoint` creates the dir explicitly. The start-up banner is `flux_banner "<game>"` (container start and every generation); keep its text.
