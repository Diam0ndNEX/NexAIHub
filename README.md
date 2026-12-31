<img src="docs/icon.png" width="96" alt="">

**Install and update:** add this source in FlareStore:
`https://raw.githubusercontent.com/Diam0ndNEX/NexAIHub/source/source.json`

# NexCore

Start, watch and talk to the AI on your own laptop, from your iPhone or iPad.
It chats, makes files, shows what the laptop is doing and keeps everything up
to date. (Called Nex AI before 4.3.2.)

```
iPhone/iPad ──(Tailscale or Wi-Fi)──> bridge :8765 ──> Basalt :8080
                                                   ├─> Hermes gateway, dashboard
                                                   └─> commands, terminal, stats
```

The app talks only to the bridge (`nexcore.exe`, written in Rust, nothing to install).
The model server stays on the laptop and is never exposed.

## On the laptop

1. Copy `bridge/services.example.json` to `bridge/services.json` and check the
   paths in it.
2. Double-click **Start Everything.bat**. It downloads `nexcore.exe` the first
   time, starts the bridge, Basalt and the
   Hermes services, and shows when each one is ready. Running it twice does no
   harm.
3. For access away from home, install Tailscale and run `bridge\nexcore.exe doctor`
   once.
4. Optional: `ops\install-startup-task.ps1` (as admin) starts the bridge before
   login, so a restart from the phone doesn't lock you out.

Two switches in `bridge/config.json` are off on purpose: `terminal_enabled` and
`commands_editable`. Restart the bridge after changing them.

## On the phone

1. Get the newest IPA: the FlareStore source above, or GitHub > Releases. Sign and install it as usual.
2. Double-click **Connect Phone.bat** on the laptop, then enter the address and the PIN.
3. More devices: Settings > Security > Add a device with a QR code.

Later updates of the bridge, Basalt and Hermes: Settings > Updates.

## Working on it

The laptop side is `nexcore/`: `cargo test`, then `cargo build --release` and
`python nexcore/tests/http_test.py` and `e2e_test.py`. The app is built and tested by
GitHub Actions; put `[test]` in the commit message for the full test run. Rules
and folder map: `AGENTS.md`. The API: `docs/BRIDGE_API.md`.
