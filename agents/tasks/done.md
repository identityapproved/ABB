# Done

- [ ] Archive completed tasks here.

## 2026-11-28

- `fix/bridge-firewall-zones` verified on the VPS (incusbr0 in its own `incus` zone, Docker egress-only, box wg, gluetun) and merged into main.
- `verify` warns when `incus-admin` has members besides the managed user (root-equivalent) and when `core.https_address` exposes the Incus API.
