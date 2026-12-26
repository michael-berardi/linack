<!-- update-contract: v1 -->
# Updates

Linack looks for a newer stable release once a day at most and makes updating one step. After a command in a terminal it may print a short notice.

| Command | Effect |
| --- | --- |
| `linack update` | Show the new version and its notes, then install it |
| `linack update --check` | Report only: exit 0 current, 10 update available, 1 check failed |
| `linack update --skip` | Hide the notice until a newer version |
| `linack update --auto on\|off\|status` | Automatic updates (off by default) |
| `linack update --rollback` | Restore the previous binary |

- One anonymous request to the public latest-release record, at most every 24 hours, without identifiers.
- No check without a terminal, when `CI` is set, or with `LINACK_NO_UPDATE_CHECK=1`. `"check_disabled": true` in `~/.config/linack/update.json` turns it off for good.
- A download has to match the release's `SHA256SUMS`. It replaces the binary in one step and keeps the previous one for at most 7 days.
- A failed check or update leaves the installed version as it is; `linack update --check` shows the cause. The log of automatic updates stays below 256 KB.
- A warm microVM keeps running the version that started it until `linack stop`.
- Homebrew installs update with `brew upgrade linack`.
- The release repository comes from the `repository` field in `clack.toml`.
