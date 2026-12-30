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
| Open the admin panel on its own address | `... \| sudo bash -s -- panel --domain panel.example.com` |
| Close it to the internet again | `... \| sudo bash -s -- panel --off` |
| Show the state of a group of three | `... \| sudo bash -s -- cluster-status` |
| Remove the relay | `... \| sudo bash -s -- uninstall relay` |
| Remove the server (keeps the database) | `... \| sudo bash -s -- uninstall server` |

### The admin panel on its own address

Normally the panel only opens through SSH. With `panel --domain` it also gets an https address. Sign-ins there need your password and a 6-digit code from an authenticator app on your phone. Sign in once right after opening it, to scan the code. If you lose the phone, `admin-password` lets you scan again.

### Staying online when a server goes down

Three servers can share the accounts and the sign-in. Any one of them can then fail without customers being locked out.

1. Rent two more servers with the same system as the first (for example Ubuntu 24.04), at different companies. They need a KVM kernel and must be reachable as root over SSH.
2. Give each its own domain, for example `api2.example.com` and `api3.example.com`, pointing to it.
3. On the first server, run the command ending in `cluster`. It asks for the two domains and each server's root password, and does the rest.

```bash
curl -fsSL https://raw.githubusercontent.com/amroodi/pingoo-install/main/install.sh | sudo bash -s -- cluster
```

The first server pauses for some seconds while its data moves. The old database is kept as `pingoo_before_group`. The three need TCP port 443 open to everyone, and UDP port 18484 open to each other. Every server also keeps a daily copy of the database for 14 days in `/var/lib/pingoo-backup`.

Two of the three must be running. A relay can run on the same machines.

### Ports

Relays need UDP port 4500 open. The server needs TCP port 443. Pingoo can share a machine with other programs such as x-ui: the installer checks its ports first and stops, without changing anything, if one is taken.

## Third-party software

The Windows setup includes the unmodified TAP-Windows6 9.27.0 driver by OpenVPN Inc., licensed under GPLv2 ([source](https://github.com/OpenVPN/tap-windows6/tree/9.27.0)).
