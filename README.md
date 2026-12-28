# Pingoo installers

Pingoo is made by Amroodi.

## Windows (players)

[**Download PingooSetup.exe**](https://github.com/amroodi/pingoo-install/releases/latest/download/PingooSetup.exe)

Windows 10 (2004 or newer) or 11, 64-bit. The setup is not code-signed yet, so Windows may show a SmartScreen warning. To remove Pingoo, use Settings > Apps; it restores every Windows setting it changed.

## Linux servers

```bash
curl -fsSL https://raw.githubusercontent.com/amroodi/pingoo-install/main/install.sh | sudo bash
```

It asks whether to install a **relay** (Ubuntu 22.04+, Debian 12+) or the **server**, meaning the backend and admin panel (Ubuntu 24.04+, Debian 12+). Only 64-bit Intel/AMD machines are supported.

1. Install the server first, on a machine whose domain already points to it.
2. In the admin panel, add a relay. It shows a ready command.
3. Run that command on the relay machine.

| Task | Command ending |
|---|---|
| Update everything on this machine | `... \| sudo bash -s -- update` |
| Set a new admin password | `... \| sudo bash -s -- admin-password` |
| Remove the relay | `... \| sudo bash -s -- uninstall relay` |
| Remove the server (keeps the database) | `... \| sudo bash -s -- uninstall server` |

Relays need UDP port 4500 open. The server needs TCP port 443. Pingoo can share a machine with other programs such as x-ui: the installer checks its ports first and stops, without changing anything, if one is taken.

## Third-party software

The Windows setup includes the unmodified TAP-Windows6 9.27.0 driver by OpenVPN Inc., licensed under GPLv2 ([source](https://github.com/OpenVPN/tap-windows6/tree/9.27.0)).
