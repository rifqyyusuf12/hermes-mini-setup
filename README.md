# hermes-mini-setup

Tailscale + [Hermes Agent](https://github.com/NousResearch/hermes-agent) on Ubuntu mini PCs, signed in with ChatGPT or Claude,
updated from this repo automatically and monitored from home. No local model.

## Install (once per PC)

```bash
wget -N https://raw.githubusercontent.com/rifqyyusuf12/hermes-mini-setup/main/hermes.sh
sudo bash hermes.sh
```

It asks for a Tailscale auth key (hidden), then opens the login menu (`hermes model`):

- **ChatGPT:** "ChatGPT or Codex Subscription", link + code.
- **Claude:** "Anthropic" -> OAuth, link + pasted code. Per the Hermes docs this needs Claude Max with extra usage credits; Pro does not work.

Use one reusable auth key tagged `tag:node` for all PCs: a tagged PC never expires and `hermes-fleet.sh` can reach it as root.
Options (env, after `sudo`): `NAME=hermes-office`, `TS_AUTHKEY`, `HERMES_USER`, `SKIP_LOGIN=1`.

**This repo is public: never commit a key or token.** Logins stay on each PC (`~/.hermes`).

## Auto-update

- **Every 15 min and at boot** each PC checks `hermes.sh` on `main`. Changed: it runs the new version as root, without questions
  and without touching the logins. To change all PCs, change `hermes.sh` on `main`.
- **Every night (~04:00)** it runs `hermes update --yes` (stable releases).
- A version that fails is not retried until `hermes.sh` changes again; the last version that worked is run instead. That is not
  a full undo, so try risky changes on one PC first.

**Whoever can push to `main` controls every PC as root.** Keep 2FA on and add no collaborators you would not give root.
Stop it on one PC: `sudo systemctl disable --now mini-update.timer mini-update-hermes.timer`.

## Monitor from a laptop (same Tailscale)

```bash
./hermes-fleet.sh status        # every hermes-* PC in one table
./hermes-fleet.sh update        # apply main now
./hermes-fleet.sh hermes        # update Hermes now
./hermes-fleet.sh run '<cmd>'   # any command, as root

ssh -t <user>@<tailscale-ip> mini-status -w          # one PC, live
ssh -t <user>@<tailscale-ip> '~/.local/bin/hermes'   # chat
```
