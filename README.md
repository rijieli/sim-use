# sim-use

A standalone macOS binary that gives agents an HTTP API for operating iOS Simulators, needing nothing but Xcode — no signing, no provisioning profiles, no extra dependencies.

> **Simulator only:** Real iOS/iPadOS devices are no longer supported.

## Agent quick start

Replace `<task>` and paste this into your agent:

```text
Follow https://github.com/rijieli/sim-use to install sim-use if needed,
start or reuse a simulator server, then complete and verify <task> via its API.
```

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/rijieli/sim-use/main/install.sh | bash
```

Or build from source:

```sh
swift build -c release
# Binary at .build/release/sim-use
```

`Sources/Runner/WDALite.m` and `Sources/Runner/routes.js` are embedded into the binary at build time by the `EmbedRunner` SwiftPM plugin, so `.build/release/sim-use` is completely self-contained.

## Usage

```sh
sim-use                  # the booted simulator on port 8100
sim-use list             # list available simulators
sim-use <sim-udid>       # boot (if needed) and attach
sim-use <sim-udid> 8101  # another simulator on another port
sim-use clean [sim-udid] # stop the server and uninstall the runner
```

```sh
curl localhost:8100/status
curl localhost:8100/ui
curl -d '{"bundleId":"com.apple.Preferences"}' localhost:8100/launch
curl -d '{"id":"com.apple.settings.bluetooth"}' localhost:8100/tap
curl -d '{"direction":"down","until":{"label":"Fonts"}}' localhost:8100/scroll
```

## API

- `GET /status`, `/ui`, `/screenshot`, `/clipboard`, `/orientation`, `/appearance`, `/hinge`
- `POST /launch`, `/app`, `/terminate`, `/open`, `/wait`, `/tap`, `/swipe`, `/scroll`, `/type`, `/alert`, `/screenshot`, `/clipboard`, `/orientation`, `/appearance`, `/hinge`, `/home`, `/routes`, `/eval`, `/quit`

Elements are located by one of `{id}`, `{label}`, `{contains}` (case-insensitive substring of label or value) or `{predicate}`, with optional `{index}` (0-based), and every route describes them in the same shape as `/ui`. Gestures take an element or a point `{x, y}`.

- **1x point-aligned screenshots:** `GET /screenshot` and `POST /screenshot` default to `scale: 1` (1x points), keeping payloads small and matching `/ui` and `/tap` coordinates 1:1 (pass `scale: 0` for native Retina).
- **System alerts:** `GET /ui` automatically surfaces active SpringBoard alerts (permission prompts, etc.) under `alert`, and `POST /alert` taps a button by `{label}` or `{index}`.
- **iPhone Duo:** `GET /status` includes `device.hinge`, `GET /hinge` reads `{angle, degrees, state}`, and `POST /hinge` accepts `{state: "fold"|"unfold"}`, `{degrees}`, or `{angle}`.

## Development

```text
Package.swift
Plugins/EmbedRunner/plugin.swift   # embeds WDALite.m and routes.js into the binary
Sources/
├── CLI/
│   ├── main.swift                 # CLI parsing and lifecycle
│   ├── Simulator.swift            # simctl JSON listing, resolution, port detection
│   ├── Builder.swift              # compiles WDALite.m into WDALite-Runner.app + xctestrun
│   └── Runner.swift               # runs xcodebuild, pushes routes, watches --routes
└── Runner/
    ├── WDALite.m                  # embedded XCUITest HTTP server + JSC/NSInvocation bridge
    └── routes.js                  # JavaScript route handlers
```

While developing new endpoints, pass `--routes Sources/Runner/routes.js` to live-reload route changes on save without rebuilding.

**Several agents** can share a simulator: if it already has a server, `sim-use` prints that server's port and exits instead of reinstalling.

## License

[MIT + NO CLAUDE License (MITNC-1.0)](LICENSE)
