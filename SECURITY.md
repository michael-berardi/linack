# Security

Report a vulnerability privately with **Report a vulnerability** on the repository's Security tab. Do not open a public issue. Include the version, the system and the steps to reproduce. Only the latest release is supported.

In scope: a container that reaches files of the Mac that were not shared with it, or writes to a read-only share; an image or archive that writes outside of its layer; access to a warm microVM by another user; a way around the checks of downloads or updates.

What separates what:

- **The microVM is the boundary.** Container root has a reduced capability set by default. Privileged containers, including the optional BuildKit worker, receive all guest capabilities. A cold run has a microVM of its own.
- **Containers in one warm microVM share a kernel.** Namespaces keep them apart, not more. Run code that you do not trust cold, or in a profile of its own.
- **The default network reaches your Mac's own services** at `host.linack.internal`. Use `--network none` for code that must not.
- **The socket of a warm microVM** has mode 0600 in a folder with mode 0700. Whoever can open it controls the microVM and can have any of your folders shared with it.
- **The optional Docker API socket** lets trusted clients run commands and request host mounts. Sharing it with a container grants full Engine control, even if the mount is read-only.

TLS certificates are always checked, images and boot files have to match their SHA-256 digests, and image archives are never unpacked onto the Mac's file system.
