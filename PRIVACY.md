# Privacy

Linack has no telemetry, accounts or analytics. Images, containers and settings stay on your Mac.

It opens network connections only for these purposes:

- **Boot files:** once, from `dl-cdn.alpinelinux.org`, checked against SHA-256 sums that are part of the program.
- **Images:** from the registry of each image that you name in `run`, `pull` or a Dockerfile, and from the login and storage servers to which that registry points. Linack asks for anonymous access and does not read your Docker logins.
- **Containers:** what programs in your containers open themselves. With the default network these connections leave from the `linack` process, so firewalls and VPNs on your Mac treat them like those of any other program. Names are looked up at the first name server that macOS uses. `--network none` allows none of this.
- **Update check:** at most once in 24 hours, one anonymous request to the public latest-release record on GitHub with the User-Agent `linack-update-check`. It contains no identifier, installed version, usage or machine data. It is off without a terminal, when `CI` is set, and with `LINACK_NO_UPDATE_CHECK=1`. See [docs/updates.md](docs/updates.md).

A container sees only the folders that you share with `-v`. It can reach programs that listen on your Mac at `host.linack.internal`, also those that accept connections from this Mac only; `--network none` prevents that.

Files on your Mac, in folders that only you can open:

- `~/.cache/linack`: boot files, images and the build cache. `linack gc --all` removes what no image needs.
- `~/.local/share/linack`: warm microVMs and named volumes. `linack delete NAME` removes a microVM.
- `~/.config/linack`: update settings.

What containers write is kept in memory and in a scratch file that has no name on the disk; both are gone when the microVM ends. `LINACK_CACHE_DIR`, `LINACK_DATA_DIR` and `LINACK_CONFIG_DIR` choose other folders.
