# FansCont

A quiet, low-presence fan controller for Apple Silicon Macs. Design: [docs/DESIGN.md](docs/DESIGN.md).

Status: **M3** — signed root helper, automatic control agent, `fan` CLI, menu bar app. Learning / MCP (M4) comes next.

## Install

Download the latest `FansCont-<version>-arm64.dmg` from [Releases](https://github.com/fly-go-run/fans-cont-public/releases/latest), open it, drag FansCont to Applications and start it. Then allow its background item in System Settings → General → Login Items & Extensions. Needs an Apple Silicon Mac with macOS 13 or later; the app is signed and notarized by Apple.

For the `fan` command, link it into your PATH:

```sh
mkdir -p ~/.local/bin && ln -sf /Applications/FansCont.app/Contents/MacOS/fan ~/.local/bin/fan
```

To remove everything, run `fan uninstall` before deleting the app.

## Build from source

```sh
scripts/build-app.sh --install   # build, sign, copy to /Applications, link ~/.local/bin/fan
fan install                      # first time: register helper + agent, then approve in System Settings
```

The menu bar app (`/Applications/FansCont.app`) registers the helper and agent when it starts, and itself as a login item the first time it runs. Quitting it does not stop the agent or the helper.

Before building or installing the app, replace `YOURTEAMID` in `Sources/FanCore/Identity.swift` with the Team ID (certificate subject OU) of your own Apple Development signing identity. All components must be signed by that same team. The Apple development certificate or signing key is not included.

## Use

Menu bar: one icon, no number. Click it for a one-line status, the quiet ↔ cool slider and the automatic-control switch.

```sh
/Applications/FansCont.app/Contents/MacOS/FansCont render <dir>   # PNGs of the popup and icons, for design review
```

```sh
fan status [--json]              # temperatures, fan speeds, who is in control
fan why                          # plain-language explanation
fan quieter | cooler             # shift the automatic balance (smart mode)
fan mode smart|rules             # smart balance, or your own steps
fan rules set 80:30,90:60,98:100 # "from 80°C fans at 30%, from 90°C 60%, …" (or: fan rules preset balanced)
fan auto | system                # automatic control on / off (off = macOS)
fan set all 40% --for 10m        # manual override; back to auto when it ends
fan log --since 1h               # decision history
fan debug sensors | keys [prefix] | read <KEY> | replay <trace> | restart-helper
fan uninstall
```

By default fans stay with macOS. The agent steps in only under sustained load (smoothed hottest die sensor ≥ 92 °C at the default balance), uses six levels with slow ramps, and eases back to minimum before handing back to macOS. Files the agent reads and writes, all plain JSON: `~/Library/Application Support/FansCont/{config.json,state.json,events.jsonl}`.

Logs: `/usr/bin/log show --last 10m --predicate 'subsystem == "com.liuxu.fanscont"'`

## Safety

Only the root helper writes to the SMC, and it accepts requests only from binaries signed by the same team. Every manual setting is a lease with a TTL. Fans go back to macOS when the lease expires, when the hottest CPU/GPU sensor stays ≥ 100 °C, before sleep, on SIGTERM, or after a helper crash. The helper refuses to take over while TG Pro, Macs Fan Control or similar helpers are running.

## Tests

```sh
swift test
```

## License

[MIT](LICENSE).
