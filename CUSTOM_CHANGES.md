# Custom distribution changes

Date: 2026-12-14
Upstream: https://github.com/Sir-MmD/vpn-ui
Upstream commit: 9b5b5b1d18a8999aedceb5ba1756fb15194c84e2
License: GPL-3.0, see LICENSE. Upstream notices and licenses are preserved.

This distribution retains VPN-UI protocol implementations, account accounting,
admin/reseller permission enforcement and service management. PasarGuard is a
product-design reference; its backend source has not been merged into this tree.

## Added or changed

- Persian-first presentation with configurable brand name, tagline and accent.
- Responsive purple styling and separate Xray / VPN-proxy navigation and filters.
- Existing user, admin and reseller operations retained under backend permission checks.
- A dedicated GitHub release workflow and checksum-verifying Linux amd64 installer.
- Pinned Xray and telemt source bootstrap usable from a source ZIP uploaded to a new repository.
- Original upstream self-update/download/upload entry points blocked in this custom distribution;
  use the verified installer for your own repository's releases.
- Initialization errors now cause the CLI to exit unsuccessfully, preventing an installer
  from treating failed credential initialization as success.
- Focused validation of branding inputs and binary-replacement API guards.

## Boundaries

- No centralized multi-node quota coordinator has been added.
- No separate PasarGuard role engine is claimed; role semantics remain VPN-UI's.
- Real protocol connectivity, kernel compatibility and full release execution require
  target-host tests; see VALIDATION.md for evidence and untested areas.
- Local panel-only test builds are not release assets. Release assets must contain
  the patched Xray runtime and required daemon bundles.
