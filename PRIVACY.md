# Privacy

Linack has no telemetry, accounts or analytics. Images and settings stay on your Mac unless you explicitly publish or export them.

It opens network connections only for these purposes:

- **Boot files:** once, from `dl-cdn.alpinelinux.org`, checked against SHA-256 sums that are part of the program.
- **Images:** from the registry of each image that you name in `run`, `pull` or a Dockerfile, and from the login and storage servers to which that registry points. `push` uploads an image to its registry. Linack uses saved logins for the named registry, falling back to Docker’s `config.json` and configured credential helpers. Registry requests use HTTPS except for HTTP fallback on loopback. `ADD` can also download HTTP(S) URLs specified by the Dockerfile.
- **BuildKit:** the Engine downloads `moby/buildkit:buildx-stable-1` on first use unless already cached or overridden by `LINACK_BUILDKIT_IMAGE`. Its privileged guest worker uses a temporary loopback HTTP registry for local bases and build results. The BuildKit cache is a separate Linux volume (`_linack_buildkit_state`), not subject to the rootfs cache limit.
- **Containers:** what programs in your containers open themselves. With the default network these connections leave from the `linack` process, so firewalls and VPNs on your Mac treat them like those of any other program. Linack resolves names within a user-defined network and forwards other DNS queries to host resolvers. `--network none` allows none of this.
- **Update check:** at most once in 24 hours, one anonymous request to the public latest-release record on GitHub with the User-Agent `linack-update-check`. It contains no identifier, installed version, usage or machine data. It is off without a terminal, when `CI` is set, and with `LINACK_NO_UPDATE_CHECK=1`. See [docs/updates.md](docs/updates.md).

A container sees only the folders that you share with `-v`, `--mount` or Compose. It can reach programs that listen on your Mac at `host.linack.internal`, also those that accept connections from this Mac only; `--network none` prevents that.

Files on your Mac, in folders that only you can open:

- `~/.cache/linack`: boot files, images and the build cache (marked with `CACHEDIR.TAG` with a rootfs layer eviction target set by `LINACK_MAX_CACHE_BYTES`, 4 GiB by default, `0` disables). `linack gc [--all] [--older-than AGE] [--max-size SIZE]` reclaims unused layers, build cache, and old unused images.
- `~/.local/share/linack`: warm microVM profiles and socket files, networks and named volumes (including Linux volume disk images). `linack delete NAME` removes a microVM.
- `~/.config/linack`: update settings, custom registry CAs and `auth.json` (mode 0600). The latter contains base64, not encrypted credentials. `linack logout SERVER` removes a Linack login, not your Docker login.

`linack engine` is opt-in and runs in the foreground. Its local Unix socket is owner-only. A client can request host mounts, use configured registry access and read container configuration, including environment variables. Never expose the socket to untrusted clients. Build caches, images and commits can contain data copied by your commands.

Profiles retain detached containers without `--rm`, including configuration, environment variables, logs and writable layers on the profile disk across VM shutdown. `linack rm` removes a container, not its volumes or images. Deletion is not secure erasure. `LINACK_CACHE_DIR`, `LINACK_DATA_DIR` and `LINACK_CONFIG_DIR` choose other folders.
