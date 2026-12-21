# use-apple

One file drives your iOS Simulator. It gives agents an HTTP API for operating a simulator and needs nothing but Xcode — no signing, no provisioning profiles, no extra dependencies.

> **Simulator only:** Real iOS/iPadOS devices are no longer supported.

Just download the one file. You don't need to clone the repo:

```sh
curl -O https://raw.githubusercontent.com/Stillmake/use-apple/main/use-apple.sh
chmod +x use-apple.sh
```

Then:

```sh
./use-apple.sh              # the booted simulator
./use-apple.sh list         # list available simulators
./use-apple.sh <sim-udid>   # boot (if needed) and attach to a specific simulator
./use-apple.sh <udid> 8101  # another simulator on another port
./use-apple.sh clean        # stop the server and uninstall the runner

curl localhost:8100/ui      # what's on screen, as JSON
curl -d '{"bundleId":"com.apple.Preferences"}' localhost:8100/launch
curl -d '{"id":"com.apple.settings.bluetooth"}' localhost:8100/tap
curl -d '{"direction":"down","until":{"label":"Fonts"}}' localhost:8100/scroll
```

**API:**

- `GET /ui`, `/screenshot`, `/clipboard`
- `POST /launch`, `/app`, `/terminate`, `/open`, `/wait`, `/tap`, `/swipe`, `/scroll`, `/type`, `/alert`, `/screenshot`, `/clipboard`, `/orientation`, `/home`

Elements are located by one of `{id}`, `{label}`, `{contains}` (case-insensitive substring of label or value) or `{predicate}`, with optional `{index}` (0-based), and every route describes them in the same shape as `/ui`. Gestures take an element or a point `{x, y}`.

- **1x point-aligned screenshots:** `GET /screenshot` and `POST /screenshot` default to `scale: 1` (1x points), keeping payloads small and matching `/ui` and `/tap` coordinates 1:1 (pass `scale: 0` for native Retina).
- **System alerts:** `GET /ui` automatically surfaces active SpringBoard alerts (permission prompts, etc.) under `alert`, and `POST /alert` taps a button by `{label}` or `{index}`.

These routes live in the `ROUTES` block of `use-apple.sh`, documented at its top. The script pushes that block to the running server on start and whenever a save changes it, so a route is added, changed or deleted by editing the script while it runs, with no rebuild. Routes are JavaScript and reach any Objective-C API through `send(target, selector, ...args)`:

```js
'POST /siri'(b) { send(send(send('XCUIDevice', 'sharedDevice'), 'siriService'), 'activateWithVoiceRecognitionText:', b.text); },
```

The runner itself keeps only `GET /status` (returns `ready`, simulator `device` metadata including `udid`/`name`/`model`/`os`/`build`/`screen`/`scale`, and `routes`), `POST /routes` (replace all routes with a JS source), `POST /eval` (run JS in the routes' context, for one-offs) and `POST /quit`, documented at the top of the embedded server code.

**Several agents** can share a simulator: if it already has a server, the script prints that server's port and exits instead of installing again.
