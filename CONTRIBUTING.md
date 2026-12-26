# Contributing

```sh
sh scripts/build_agent.sh       # after each change of platform/linux/linack_ns.c; needs ld.lld
clack build --release . && sh scripts/sign_local.sh
clack test .
clack verify .
tests/e2e.sh                    # real microVMs; downloads Alpine once
```

- Add a `#[test]` or a line in `tests/e2e.sh` with each change of behavior. Tests in `src/` must not use the network.
- Every `extern "C"` declaration carries `#[axiom]`. C and Objective-C are for system calls that Clack cannot make.
- Never turn off TLS verification or a checksum.
- No personal names, private paths or credentials in code, docs or fixtures.
- Update the docs and `CHANGELOG.md` in the same change.

Contributions are licensed under Apache-2.0.
