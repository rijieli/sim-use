// Each "METHOD /path" maps a JSON body to the response's value; the native globals send, jpeg, crop, tapAsync and log
// are documented at the top of WDALite.m. All geometry is in points.
//
// An element is located by one of {id} (accessibility identifier), {label}, {contains} (case-insensitive substring of
// label or value) or {predicate} (NSPredicate format), with optional {index} (0-based, default firstMatch).
// Elements are described everywhere as {type, label?, id?, value?, placeholder?, selected?, disabled?, rect:[x,y,w,h]}.
// A target is a located element or a point {x, y}. Locating waits up to `timeout` seconds (default 5).
//
//   GET  /ui                                          -> {app, screen:[w,h], elements:[element], alert?:[element]}
//   GET  /screenshot                                  -> {jpeg}  base64, 1x points (matches /ui coordinates)
//   POST /screenshot {id|label|contains|predicate | element | rect?, quality?, scale?}
//                                                     -> {jpeg}  element, rect:[x,y,w,h], or full screen;
//                                                        quality 0–1 (default 0.8), scale in px/pt (default 1; 0 = native)
//   POST /app        {bundleId}                       -> {app}   attach to and activate an app; stays attached across reloads
//   POST /launch     {bundleId, args?, env?}          -> {app}   launch fresh and attach
//   POST /terminate  {bundleId}
//   POST /open       {url}                            open a URL or deep link
//   POST /wait       {id|label|contains|predicate | element, gone?, timeout?}
//                                                     -> element & {hittable} once it exists, or null once gone; 408 on timeout
//   POST /tap        {x,y | id|label|contains|predicate | target, double?, duration?}
//                                                     a duration in seconds holds the press (long press)
//   POST /swipe      {from, to, velocity?}            from/to are targets; a flick at velocity points/s, default 1500
//   POST /scroll     {direction, in?, until?, max?}   -> element & {hittable} | null   direction "up"|"down"|"left"|"right"
//   POST /type       {text?, id|label|contains|predicate | element?, clear?}
//                                                     taps element (if given), optionally clears it, then types text
//   POST /alert      {label? | index?, timeout?}      tap a button on an active system alert (default index 0)
//   GET  /clipboard                                   -> {text}
//   POST /clipboard  {text}                           set the simulator pasteboard
//   GET  /orientation                                 -> {value}
//   POST /orientation {value}                         "portrait" | "portraitUpsideDown" | "landscapeLeft" | "landscapeRight"
//   GET  /appearance                                  -> {value}  "light" | "dark" | "unspecified"
//   POST /appearance  {value?}                        "light" | "dark" | "toggle" (omitting value toggles light/dark)
//   GET  /hinge                                       -> {angle, degrees, state}  iPhone Duo hinge state
//   POST /hinge       {state | degrees | angle}       state "fold"|"unfold", degrees 0–180, or angle in radians
//   POST /home
//   POST /run         {steps: [[action, body?], ...], ui?}
//                                                     run routes sequentially, stop on first error with {completed, failed, ui}

const fail = (status, message, extra) => { throw Object.assign(new Error(message), { status, ...extra }); };
const snapshotUI = () => { try { return routes['GET /ui'](); } catch { return undefined; } };
const App = id => send(send('XCUIApplication', 'alloc'), 'initWithBundleIdentifier:', id);
const device = () => send('XCUIDevice', 'sharedDevice');
const screen = () => send(send(send('XCUIScreen', 'mainScreen'), 'screenshot'), 'image');
const defaults = send('NSUserDefaults', 'standardUserDefaults');
const HOME = 'com.apple.springboard';

// The attached app is kept in the runner's defaults, so pushing new routes does not detach it.
let app = App(send(defaults, 'stringForKey:', 'sim-use.app') ?? HOME);
function attach(bundleId) {
  if (!bundleId || typeof bundleId !== 'string') fail(400, 'Provide {bundleId}');
  app = App(bundleId);
  send(defaults, 'setObject:forKey:', bundleId, 'sim-use.app');
  return app;
}

const LOCATORS = ['id', 'label', 'contains', 'predicate'];
const ORIENTATIONS = ['unknown', 'portrait', 'portraitUpsideDown', 'landscapeLeft', 'landscapeRight', 'faceUp', 'faceDown'];
const APPEARANCES = ['unspecified', 'light', 'dark'];

function query(b) {
  const keys = LOCATORS.filter(k => b[k] != null);
  if (keys.length !== 1) fail(400, `Locate an element with one of {${LOCATORS.join(', ')}}`);
  const k = keys[0];
  const predicate = k === 'predicate'
    ? send('NSPredicate', 'predicateWithFormat:argumentArray:', b.predicate, [])
    : k === 'contains'
      ? send('NSPredicate', 'predicateWithFormat:argumentArray:', 'label CONTAINS[cd] %@ OR value CONTAINS[cd] %@',
             [b.contains, b.contains])
      : send('NSPredicate', 'predicateWithFormat:argumentArray:', k === 'id' ? 'identifier == %@' : 'label == %@',
             [b[k]]);
  const matches = send(send(app, 'descendantsMatchingType:', 0), 'matchingPredicate:', predicate);
  return b.index != null ? send(matches, 'elementBoundByIndex:', b.index) : send(matches, 'firstMatch');
}

function find(b, settle = false) {
  const e = query(b);
  if (!send(e, 'waitForExistenceWithTimeout:', b.timeout ?? 5)) fail(404, `No element ${JSON.stringify(b)}`, { ui: snapshotUI() });
  if (settle) {
    const deadline = Date.now() + 500;
    while (!send(e, 'isHittable') && Date.now() < deadline) send('NSThread', 'sleepForTimeInterval:', 0.05);
  }
  return e;
}

// A point or an element's center, as an XCUICoordinate.
function at(t) {
  if (t?.x != null) return send(send(app, 'coordinateWithNormalizedOffset:', [0, 0]), 'coordinateWithOffset:', [t.x, t.y]);
  return send(find(t ?? {}, true), 'coordinateWithNormalizedOffset:', [0.5, 0.5]);
}

// XCUIElementType, in enum order.
const TYPES = ['Any', 'Other', 'Application', 'Group', 'Window', 'Sheet', 'Drawer', 'Alert', 'Dialog', 'Button',
  'RadioButton', 'RadioGroup', 'CheckBox', 'DisclosureTriangle', 'PopUpButton', 'ComboBox', 'MenuButton', 'ToolbarButton',
  'Popover', 'Keyboard', 'Key', 'NavigationBar', 'TabBar', 'TabGroup', 'Toolbar', 'StatusBar', 'Table', 'TableRow',
  'TableColumn', 'Outline', 'OutlineRow', 'Browser', 'CollectionView', 'Slider', 'PageIndicator', 'ProgressIndicator',
  'ActivityIndicator', 'SegmentedControl', 'Picker', 'PickerWheel', 'Switch', 'Toggle', 'Link', 'Image', 'Icon',
  'SearchField', 'ScrollView', 'ScrollBar', 'StaticText', 'TextField', 'SecureTextField', 'DatePicker', 'TextView', 'Menu',
  'MenuItem', 'MenuBar', 'MenuBarItem', 'Map', 'WebView', 'IncrementArrow', 'DecrementArrow', 'Timeline',
  'RatingIndicator', 'ValueIndicator', 'SplitGroup', 'Splitter', 'RelevanceIndicator', 'ColorWell', 'HelpTag', 'Matte',
  'DockItem', 'Ruler', 'RulerMarker', 'Grid', 'LevelIndicator', 'Cell', 'LayoutArea', 'LayoutItem', 'Handle', 'Stepper',
  'Tab', 'TouchBar', 'StatusItem'];
const CONTROLS = new Set(['Button', 'Switch', 'Toggle', 'TextField', 'SecureTextField', 'SearchField', 'TextView',
  'Slider', 'Link', 'Key', 'Icon', 'Cell', 'SegmentedControl']);
const CONTAINERS = new Set(['Application', 'Window', 'Group', 'Table', 'CollectionView', 'ScrollView', 'Toolbar',
  'NavigationBar', 'TabBar', 'Keyboard']);

// Flattens the snapshot to on-screen controls and text. Containers are walked but not listed, a labelled control
// stands for its subtree (its row text and chevrons add nothing), and unlabelled images (SF Symbol names) are dropped.
// An element or snapshot as an element description, its rect clipped to [X, Y, W, H]; null when clipped away.
function describe(s, [X, Y, W, H]) {
  const raw = send(s, 'elementType'), type = TYPES[raw] ?? raw;
  const label = send(s, 'label') ?? '', id = send(s, 'identifier') ?? '';
  let value = send(s, 'value');
  value = value == null || String(value) === label ? '' : String(value);
  const [x, y, w, h] = send(s, 'frame');
  const l = Math.max(x, X), t = Math.max(y, Y), r = Math.min(x + w, X + W), b = Math.min(y + h, Y + H);
  if (r <= l || b <= t) return null;
  const e = { type };
  if (label) e.label = label;
  if (id && id !== label) e.id = id;
  if (value) e.value = value;
  else if (send(s, 'placeholderValue')) e.placeholder = send(s, 'placeholderValue');
  if (send(s, 'isSelected')) e.selected = true;
  if (!send(s, 'isEnabled')) e.disabled = true;
  e.rect = [l, t, r - l, b - t].map(Math.round);
  return e;
}

// A live element's description with whether a tap would reach it; off-screen elements keep their unclipped rect.
function located(e) {
  return { ...(describe(e, send(app, 'frame')) ?? describe(e, [-Infinity, -Infinity, Infinity, Infinity])),
           hittable: !!send(e, 'isHittable') };
}

function collect(s, screen, out) {
  const e = describe(s, screen), children = send(s, 'children') ?? [];
  const text = e && (e.label || e.value || (e.id && e.type !== 'Image'));
  const control = CONTROLS.has(e?.type);
  const listed = e && !CONTAINERS.has(e.type)
    && (control ? text || !children.length : text && (e.type !== 'Other' || !children.length));
  if (listed) out.push(e);
  if (listed && control && e.label) return;
  for (const child of children) collect(child, screen, out);
}

var routes = {
  'GET /ui'() {
    // An app sent to the background stays attached; meanwhile the screen is read from the home screen.
    const shown = send(app, 'state') === 4 ? app : App(HOME);  // 4: XCUIApplicationStateRunningForeground
    const root = send(shown, 'snapshotWithError:', null) ?? fail(500, 'Cannot snapshot ' + send(shown, 'bundleID'));
    // Prefer the first Window child's frame so unfolded iPhone Duo uses its oriented bounds instead of transposed root.frame.
    const win = (send(root, 'children') ?? []).find(c => send(c, 'elementType') === 4);
    const frame = win ? send(win, 'frame') : send(root, 'frame');
    const elements = [], seen = new Set();
    collect(root, frame, elements);
    const out = {
      app: send(shown, 'bundleID'),
      screen: [Math.round(frame[2]), Math.round(frame[3])],
      elements: elements.filter(e => !seen.has(JSON.stringify(e)) && seen.add(JSON.stringify(e))),
    };
    // Surface system alerts (permission prompts, etc.) hosted by SpringBoard so agents don't get stuck blind.
    if (send(shown, 'bundleID') !== HOME) {
      const sbAlert = send(send(App(HOME), 'alerts'), 'firstMatch');
      if (send(sbAlert, 'exists')) {
        const snap = send(sbAlert, 'snapshotWithError:', null);
        if (snap) {
          const alertEls = [];
          collect(snap, frame, alertEls);
          if (alertEls.length) out.alert = alertEls;
        }
      }
    }
    return out;
  },
  'GET /screenshot'() {
    return { jpeg: jpeg(screen(), 0.8, 1) };
  },
  'POST /screenshot'(b) {
    const q = b.quality ?? 0.8, s = b.scale ?? 1, loc = b.element ?? b;
    if (b.rect) {
      if (b.rect.length !== 4) fail(400, 'rect is [x, y, w, h]');
      return { jpeg: jpeg(crop(screen(), b.rect), q, s) };
    }
    const img = LOCATORS.some(k => loc[k] != null) ? send(send(find(loc), 'screenshot'), 'image') : screen();
    return { jpeg: jpeg(img, q, s) };
  },
  'POST /app'(b) {
    send(attach(b.bundleId), 'activate');
    return { app: b.bundleId };
  },
  'POST /launch'(b) {
    attach(b.bundleId);
    send(app, 'setLaunchArguments:', b.args ?? []);
    send(app, 'setLaunchEnvironment:', b.env ?? {});
    send(app, 'launch');
    return { app: b.bundleId };
  },
  'POST /terminate'(b) {
    if (!b.bundleId || typeof b.bundleId !== 'string') fail(400, 'Provide {bundleId}');
    send(App(b.bundleId), 'terminate');
  },
  'POST /open'(b) {
    const url = b.url ? send('NSURL', 'URLWithString:', b.url) : null;
    if (!url) fail(400, 'Provide a valid {url}');
    send(app, 'openURL:', url);
  },
  'POST /wait'(b) {
    const loc = b.element ?? b, timeout = loc.timeout ?? b.timeout ?? 5;
    const e = query(loc);
    if (b.gone) {
      if (!send(e, 'waitForNonExistenceWithTimeout:', timeout)) fail(408, `Still there: ${JSON.stringify(loc)}`, { ui: snapshotUI() });
      return null;
    }
    if (!send(e, 'waitForExistenceWithTimeout:', timeout)) fail(408, `Never appeared: ${JSON.stringify(loc)}`, { ui: snapshotUI() });
    return located(e);
  },
  'POST /tap'(b) {
    if (b.double && b.duration != null) fail(400, 'Tap with one of double or duration');
    const point = at(b.target ?? b);
    b.duration != null ? send(point, 'pressForDuration:', b.duration) : send(point, b.double ? 'doubleTap' : 'tap');
  },
  'POST /swipe'(b) {
    send(at(b.from), 'pressForDuration:thenDragToCoordinate:withVelocity:thenHoldForDuration:', 0, at(b.to),
         b.velocity ?? 1500, 0);
  },
  'POST /scroll'(b) {
    const swipe = { down: 'swipeUp', up: 'swipeDown', right: 'swipeLeft', left: 'swipeRight' }[b.direction]
      ?? fail(400, 'direction is one of up, down, left, right');
    const view = b.in ? find(b.in) : app;
    if (!b.until) return send(view, swipe), null;
    const goal = query(b.until);
    for (let i = 0; i < (b.max ?? 10); i++) {
      if (send(goal, 'exists') && send(goal, 'isHittable')) return located(goal);
      send(view, swipe);
    }
    if (send(goal, 'exists') && send(goal, 'isHittable')) return located(goal);
    fail(404, `Not reached by scrolling ${b.direction}: ${JSON.stringify(b.until)}`, { ui: snapshotUI() });
  },
  'POST /type'(b) {
    const loc = b.element ?? b;
    const target = LOCATORS.some(k => loc[k] != null) ? find(loc, true) : app;
    if (target !== app) send(target, 'tap');
    if (b.clear) {
      const focused = target === app
        ? send(send(send(app, 'descendantsMatchingType:', 0), 'matchingPredicate:',
               send('NSPredicate', 'predicateWithFormat:argumentArray:', 'hasKeyboardFocus == YES', [])), 'firstMatch')
        : target;
      if (target !== app || send(focused, 'exists')) {
        const val = send(focused, 'value'), ph = send(focused, 'placeholderValue');
        if (typeof val === 'string' && val.length && val !== ph) send(focused, 'typeText:', '\u0008'.repeat(val.length));
      }
    }
    if (b.text) send(target, 'typeText:', b.text);
  },
  'POST /alert'(b) {
    const alert = send(send(App(HOME), 'alerts'), 'firstMatch');
    if (!send(alert, 'waitForExistenceWithTimeout:', b.timeout ?? 5)) fail(404, 'No system alert', { ui: snapshotUI() });
    const btns = send(alert, 'buttons');
    const btn = b.label != null
      ? send(btns, 'objectForKeyedSubscript:', b.label)
      : send(btns, 'elementBoundByIndex:', b.index ?? 0);
    if (!send(btn, 'exists')) fail(404, `No alert button ${JSON.stringify(b)}`, { ui: snapshotUI() });
    send(btn, 'tap');
  },
  'GET /clipboard'() {
    return { text: send(send('UIPasteboard', 'generalPasteboard'), 'string') ?? '' };
  },
  'POST /clipboard'(b) {
    send(send('UIPasteboard', 'generalPasteboard'), 'setString:', b.text ?? '');
  },
  'GET /orientation'() {
    const raw = send(device(), 'orientation');
    return { value: ORIENTATIONS[raw] ?? raw };
  },
  'POST /orientation'(b) {
    const raw = typeof b.value === 'string' ? ORIENTATIONS.indexOf(b.value) : b.value;
    if (!Number.isInteger(raw) || raw < 1 || raw > 4) fail(400, `value is one of ${ORIENTATIONS.slice(1, 5).join(', ')}`);
    send(device(), 'setOrientation:', raw);
    return { value: ORIENTATIONS[raw] };
  },
  'GET /appearance'() {
    const raw = send(device(), 'appearance');
    return { value: APPEARANCES[raw] ?? raw };
  },
  'POST /appearance'(b) {
    const raw = b.value == null || b.value === 'toggle'
      ? (send(device(), 'appearance') === 2 ? 1 : 2)
      : typeof b.value === 'string' ? APPEARANCES.indexOf(b.value) : b.value;
    if (!Number.isInteger(raw) || raw < 1 || raw > 2) fail(400, 'value is one of light, dark, toggle');
    send(device(), 'setAppearance:', raw);
    return { value: APPEARANCES[raw] };
  },
  'GET /hinge'() {
    const h = send(device(), 'hinge') ?? fail(400, 'Device has no hinge');
    const angle = send(h, 'angle');
    return { angle, degrees: Math.round(angle * 180 / Math.PI), state: angle === 0 ? 'folded' : 'unfolded' };
  },
  'POST /hinge'(b) {
    const h = send(device(), 'hinge') ?? fail(400, 'Device has no hinge');
    const angle = b.state === 'fold' ? 0
      : b.state === 'unfold' ? Math.PI
      : b.degrees != null ? b.degrees * Math.PI / 180
      : b.angle;
    if (typeof angle !== 'number' || Number.isNaN(angle)) fail(400, 'Provide {state: "fold"|"unfold"}, {degrees}, or {angle}');
    send(h, 'setAngle:', angle);
    return { angle, degrees: Math.round(angle * 180 / Math.PI), state: angle === 0 ? 'folded' : 'unfolded' };
  },
  'POST /home'() {
    send(device(), 'pressButton:', 1);  // 1: XCUIDeviceButtonHome
    attach(HOME);
  },
  'POST /run'(b) {
    if (!Array.isArray(b.steps)) fail(400, 'Provide {steps: [[action, body?], ...]}');
    const resolved = b.steps.map((step, i) => {
      if (!Array.isArray(step) || typeof step[0] !== 'string') fail(400, `Step ${i} must be [action, body?]`);
      const [action, body = {}] = step;
      if (action === 'run' || action === 'POST /run') fail(400, `Step ${i}: nested run is not allowed`);
      const key = action.includes(' ') ? action : (routes[`POST /${action}`] ? `POST /${action}` : `GET /${action}`);
      const fn = routes[key];
      if (!fn) fail(400, `Step ${i}: unknown action ${action}`);
      if (body == null || typeof body !== 'object' || Array.isArray(body)) fail(400, `Step ${i}: body must be an object`);
      return { action, fn, body };
    });
    const results = [];
    for (let i = 0; i < resolved.length; i++) {
      const { action, fn, body } = resolved[i];
      try {
        results.push(fn(body) ?? null);
      } catch (e) {
        fail(e.status ?? 500, e.message ?? String(e), {
          completed: i,
          failed: { index: i, action, body },
          ui: e.ui ?? snapshotUI(),
        });
      }
    }
    const out = { completed: results.length, results };
    if (b.ui) out.ui = snapshotUI();
    return out;
  },
};
