# wland — Wayland compositor in the browser

A library that shows unmodified Wayland apps (foot, nautilus) in a web page:
**core** (`core/`, Zig compositor → wasm), **relay** (`server/`, Zig; owns the
Wayland socket, intercepts fd-carrying messages) and **client** (`lib/`,
TypeScript; npm subpaths `wland/client` (engine + view · input · wm modules
composed, all re-exported) · `wland/engine` · `wland/headless`, a
DOM-free scene for Node scripts and tests · `wland/keymaps`, built-in
keyboard layouts).
Relay ⇄ engine speak STREAM v2 over a WebSocket or a byte stream; pixels travel in the
stream (copy) or stay in shared memory by handle (procfd/kwshm — the
unkernel path); GPU clients' dmabufs are copied like shm (`--dmabuf
readback`) or named by their virtio-gpu resource for the page's renderer
(`--dmabuf virtgpu`, COMMIT kind 2 — the unkernel path); a client can also
name content only the page knows by an id (`--external-buffers`,
`wland_external_buffer_manager_v1`, COMMIT kind 3 — unkernel's Vulkan).

## Docs — read when relevant, not upfront

| When | Read |
| --- | --- |
| Starting work / picking a task | `.agents/plan.md` — architecture, open items, what was tried and why, current limits |
| Touching relay, core, engine or STREAM code | `.agents/gotchas.md` — the section for that area |
| Writing or debugging tests, E2E, CDP; fresh container | `.agents/testing.md` |
| Finding where something lives | `.agents/layout.md` |
| Link framing, buffer release, ACKs | `protocol/STREAM.md` |
| Why something was done a certain way | `git log -S` / `git log -- <file>` (history lives in commits) |

## Commands

```sh
zig build                     # wlandr + wland-fixture + wasm (ReleaseFast; wasm → lib/, committed: rebuild after core/ changes)
zig build release             # static wlandr, linux x64 + arm64 → zig-out/release/: wlandr-linux-* (full, the package ships) + wlandr-link-linux-* (-Dhttp=false -Dsession=false ReleaseSmall, guests; GitHub release only)
zig build -Doptimize=Debug    # symbols + safety; use when chasing UB
zig build test                # native unit tests; also run with -Doptimize=Debug, -Dhttp=false and -Dsession=false
npm test                      # zig test + smoke + typecheck + node --test test/*.test.ts (needs zig build)
npm run typecheck             # tsc (TypeScript 7) over lib/ and test/
npm run build                 # obuild: zig builds, then lib/ → dist/ (+ the wasm, the release wlandr binaries brotli'd); dist/ is wlandr's default web root (lib/index.html)
tools/smoke.sh                # fast: build + tests + static serving
tools/run-poc.sh > /tmp/poc.log 2>&1   # browser E2E: chromium + app fixtures (redirect to a file; a pipe makes it hang)
tools/run-poc.sh foot gtk     # ...only some groups; all CDP checks live in tools/browser-e2e.ts (pages: test/browser)
tools/run-poc.sh --demo       # human demo on :8080; then `tools/wland-run foot`
node tools/firefox-smoke.ts   # headless Firefox (WebDriver BiDi): handle demo + relay/term smoke, not the full E2E
node tools/relay-e2e-test.ts  # real relay over --link unix: ⇄ Node engine, app fixtures
node tools/headless-e2e-test.ts  # app fixtures ⇄ wland/headless over the relay's WS, no browser
WLAND_E2E_APPS=real node tools/headless-e2e-test.ts  # ...with the real apps (foot, nautilus, weston…; any E2E)
(cd web && bun run build)     # the demo page (fully in-page, not in the package; no test uses it)
python3 tools/gen_protocol.py # after touching protocol/*.xml
python3 tools/gen_keymaps.py  # after changing its layout list (needs xkbcli: libxkbcommon-utils)
```

## How the current design holds together (why + the rest: `.agents/gotchas.md`)

These are facts about today's code, listed so they don't get broken by
accident. They are not design constraints: a deliberate redesign can change
any of them (update this list when it does).

- `lib/` and `test/` are TypeScript that Node runs unbuilt (type stripping):
  erasable syntax only (no enums/namespaces/parameter properties), `.ts`
  import extensions, `import type` for types; exported functions spell out
  their types (isolatedDeclarations: obuild emits `dist/*.d.mts` per file).
  The package exports `dist/`; tests and the web page import `lib/` source.
- Zig 0.16 std is reworked; `~/.zvm/0.16.0/lib/std/` has the actual API.
- App socket reads go through `shm.recvWithFds` (plain reads drop SCM_RIGHTS fds).
- FD RULE: a global is advertised only if the relay handles its fd args — at
  every version bumped through, per the XML.
- `wl_buffer.release`: once per busy period and only after an attach — decided
  in `relay.zig` `settleRelease`, on the app thread; the engine doesn't release.
- Pool reads go between `shm.beginAccess`/`endAccess` (pool size is a client
  claim; SIGBUS).
- Input is role-gated (keyboard → toplevels only, pointer not to cursor
  surfaces) and focus-gated; a leave for a destroyed surface kills the client.
  Seat events go to every wl_pointer/wl_keyboard/wl_touch/data device a
  client made, from every wl_seat binding (Firefox binds it twice), one
  serial, versions gated per object (`SeatObjects`, at most 8 per kind).
- Touch: a finger reaches a client as wl_touch only if it has one
  (`touchBound`, 'touch-bound'), else as the pointer — never both, decided
  per finger at its down (input.ts `touchPath`); touch calls for a client
  without one are ignored. A point stays with the surface it went down
  on; its down serial counts where a held press does (move/resize,
  set_selection), but start_drag refuses it. The core cancels a client's
  points itself when a move/resize names one, its window is minimized or
  hidden, or the embedder goes; a destroyed or unmapped surface drops its
  points silently (no up, no cancel).
- xdg_toplevel.move/resize start a grab only for a press still held on
  that window, or a touch point still down on it (core `inImplicitGrab` /
  `touchGrab`; wm.ts re-checks the DOM's buttons and ends a grab whose
  button is up). A popup's x/y counts from the parent's
  set window geometry to its own (`surfaceAbs`), not from surface origins.
  Popups are constrained to the output (xdg_positioner flip/slide/resize)
  only once the embedder told the core where the window's geometry is
  (`setWindowPosition`: wm.ts and headless do it themselves; an embedder
  with its own `mount` must) — unknown, they are placed as the positioner
  says; reactive ones are re-placed when the window moves.
- The engine re-reads subsurface/popup positions and ranks ('position'
  events) only after a link message that left the core's `positions_dirty`
  set (`wland_take_positions_dirty`): core code that moves, restacks,
  reparents or unmaps one must raise it (`restacked` when ranks change).
- Pointer constraints: the core owns the state (when a lock/confinement
  applies); the embedder only asks the browser for Pointer Lock when told
  ('pointer-lock') and reports grant/loss — `locked` goes out on the
  browser's grant, never before. The implicit grab is pointer capture.
- WIRE frames hold whole messages; frame order within a link message matters.
- Server-allocated ids are one dense space; primary offers are typed via SRVOBJ,
  dmabuf `create` wl_buffers named to the relay by DMABUF_CREATED.
- linux-dmabuf is opt-in (`wlandr --dmabuf`): the relay's FEATURE frame, first
  on a link, is what makes the core advertise it; plane fds stay in the relay.
  With virtgpu a FEATURE dmabuf_kind goes first, and a core whose embedder
  has no GPU source (`wland_set_gpu_source`, from `EngineOptions.gpu`)
  then leaves it off: GPU clients fall back to wl_shm.
- A conn's COMMITs (shm handles, virtgpu resources) share one serial space
  (`AppConn.next_serial`) and one Pending/ACK ledger in `relay.zig`; a
  virtgpu COMMIT holds a GEM-handle reference (`virtgpu.Importer`, counted
  relay-wide: one handle per object) until its ACK. The render node is open
  only while a handle is held (each open DRM file costs the page a host
  virgl context). `--dmabuf virtgpu:@fake` is a test-only stand-in device,
  never in the usage text.
- External buffers (`wland_external_buffer_manager_v1`, our own protocol:
  a wl_buffer from a u64 id) are offered only when the relay sent
  FEATURE external_buffer (`wlandr --external-buffers`) AND the embedder
  resolves them (`GpuSource.resolveExternal`; `wland_set_gpu_source` is a
  mask, bit 0 virtgpu, bit 1 external, external off unless set) — the
  global's presence is the client's capability signal, so a bind while off
  is refused. The client's claims (format, sides ≤ 16384, flags) are held
  to `stream.ExternalRef` rules in the core, the relay and the engine;
  the relay uses no device or fence wait. Only an explicitly enabled
  session offers v2. Its optional retain fd stays local and is held by
  the pending COMMITs through buffer destruction. COMMITs of
  kind 3 ride the conn's serial space and ACK ledger like virtgpu's, and
  are the same content kind as virtgpu's for the full-rect rule.
- A surface's full-buffer damage rect follows the dims AND the kind
  (pixels / GPU resource) of what the engine last showed (`SurfaceState`).
- The embedder's clipboard (pipe_read reads, its own selection offered to
  apps) exists only on a link whose relay sent FEATURE selection_cache;
  without it (wlandr 0.1.0) nothing of it is sent or offered and the page
  bridge is inert (`Engine.selectionBridged()`).
- Frame callbacks fire on exactly one side per link (WS: relay; stream: engine).
- Every clipboard pipe fd stays in the relay, the page bridge's too: the
  embedder's own selection is core state (its bytes in wasm; a receive is
  answered with them — to a relay that announced FEATURE selection_cache
  (wlandr) each payload once per link, FDMSG own_pipe — and the relay
  writes the app's pipe on its one capped writer thread), and the engine
  reads an app's selection through FDMSG pipe_read (the relay makes and
  reads the pipe). Offered to the keyboard-focused client only, like any
  selection; set or cleared (set_selection, primary too) only by the
  keyboard-focused client, or one naming a recent input serial of its own
  while no other client had input since; start_drag needs a pointer press
  still held (not a touch down). In the page, a paste chord's keys wait for the browser's paste
  event (input's `clipboard` hooks), so the app reads the new selection.
- The embedder's own drag (an HTML drag over the page, `lib/dnd.ts`;
  `Engine.dragBegin`, core `beginOwnDrag`) is a `Drag` with `own` set and
  no client source: no press needed, no 'drag-start'/'drag-end', driven
  by the same dragMotion/dragDrop/dragCancel. Its types are known from the
  start, its bytes only at the page's drop (`dragData`, before
  `dragDrop`): a receive before then is held in the core (`OwnDrag.held`)
  and answered then, or EOF the moment its offer stops being the target or
  the drag ends without them — never left blocking. Answers are FDMSG pipe
  with the bytes (the relay's writer thread; no pipe fd leaves it), so
  like the clipboard bridge it exists only on a link with FEATURE
  selection_cache. The page holds a pointerless input grab while the drag
  is over the desktop; drops on the desktop never reach the page. Dropped
  files: the embedder's `files` hook turns them into URIs (text/uri-list),
  else a file ≤ 4 MiB is its content under its type; their bytes come
  after the drop (`dragDrop(true)`, then `dragData`): receives on the
  drop's offers wait in the core, and the page gives up after
  `filesTimeout` — wland itself never stores a file.
- Window states (maximized, fullscreen, minimized) are core state: the embedder
  asks (`setMaximized/setFullscreen/setMinimized`) and reacts to the events;
  restoring a minimized window is only ever the embedder's. Tiled edges
  (`setTiled`) are core state too but only the embedder's to set. Hidden
  (`setVisible`) is the embedder's alone and not a window state: rendered
  for like minimized (callbacks held, `suspended`), nothing else changes.
  Calls that configure return a token (`cause` on the 'configure' event);
  'acked' tells which configure a commit applied.
- `activated` follows keyboard focus (keyboardEnter/Leave reconfigure the
  toplevel); a 'surface' event with role none means unmapped — the role
  object went, or attach(NULL) was committed.
- The keymap is the embedder's (`EngineOptions.keymap`, `setKeymap`; xkb
  text, `wland/keymaps` has built-in layouts, US by default): the core
  sends it verbatim (it never parses it) with a modifier-key table the
  engine reads from the same text (lib/keymap.ts: AltRight is Mod5 where
  the layout makes it ISO_Level3_Shift), resends to bound keyboards on a
  change; wland_init starts from the built-in, so the engine re-applies it
  per link. On a session link init's 4th word says a set_keymap (CALL 41)
  follows, else the relay's core goes back to US. Input's level fixes and
  headless type() go by `engine.keymap()` (char → key + level), never a
  hardcoded US table.
- Input method (`zwp_input_method_manager_v2` 1): one per seat, a second
  gets `unavailable`; active while the keyboard-focused client's text input
  is enabled (activate + its surrounding text/cause/content type + done,
  state + done per text-input commit, deactivate + done). Its commit is
  applied to that text input as preedit/delete/commit_string + done. One
  preedit per text input: the latest source (it or the page's composition)
  wins, a source's cleanup clears only its own. Popup surface and keyboard
  grab are inert (no keymap fd is ever sent: FD RULE).
- Presentation feedback is the core's on every link (latched by commit,
  presented/discarded at the next tick); `presented` crosses as a PRESENTED
  frame whose time the relay overwrites with its CLOCK_MONOTONIC — no
  engine clock ever reaches an app as a presentation time.
- Wasm exports that can emit events call `flushOut()`; every `extern "env"` must
  exist in engine.ts imports (LinkError otherwise); wasm `u32` args arrive in JS as `i32` (`>>> 0`).
- A commit's `pixels` is valid only during dispatch and dies at the first engine
  call; a GPU commit's `image` (what `EngineOptions.gpu` resolved) is drawn
  during dispatch, then released and ACKed — nothing reads the resource later.
- `#desktop` is owned by the lib; React doesn't render into it.
- wlandr's socket: `--display NAME` or the first free `wayland-N`, held by
  flock on `<name>.lock` (`server/src/socket.zig`); it never reads
  `$WAYLAND_DISPLAY` and never replaces a live socket.
- X11 apps: wlandr claims an X display and starts `xwayland-satellite` (not
  shipped) for the first X client, handing it only the listeners
  (`server/src/xwayland.zig`); `x11 display: :N` is logged before the ready
  line and left in `<socket>.x11`; `--xwayland-display N` claims exactly
  :N or none (a live server on it: no X, never another number). A start that dies at once refuses the
  X clients left queued, so it never spins and never gives up.
- Per-app output scale: `wlandr --lodpi` also listens on `<display>-lodpi`
  (`lodpi socket:` logged before the ready line); its apps get a CONN_SCALE
  1 in their CONN_OPEN's message, and the core pins them (`Conn.scale_pin`):
  every scale an app is told (wl_output scale/mode, preferred_buffer_scale,
  preferred_scale) goes through `scaleOf`, and dpr changes skip pinned
  conns. Everything else stays logical. wlandr's own satellite connects
  there when both are on.
- Headless chromium: `env -u WAYLAND_DISPLAY` (our socket is often the
  default `wayland-0`).
- E2E apps are `wland-fixture` modes (`test/fixture/`, Zig on core's wire
  codec, no libwayland), one per real app they stand in for, mirroring what
  the tests read off it (output format, `WAYLAND_DEBUG` log, layout and
  click positions); `test/support/apps.ts` maps roles to fixture or real
  (`WLAND_E2E_APPS=real`). A test that needs a new app behaviour grows the
  fixture, not a dependency.

## Workflow

- Protocol logic is quickest to debug with native unit tests (core TestSink,
  relay harness). Input changes: run-poc's `foot` group (its `sweep` phase)
  covers the pointer paths key-event tests miss.
- STATUS in `.agents/plan.md` tracks what's open.
- Browser E2E (run-poc) is not the default check: run it only when the
  browser surface changed (`lib/view`, `present`, `input`, `wm`, `client`),
  and then only the groups concerned. App-level behaviour is checked without
  a browser (`tools/headless-e2e-test.ts`). `.agents/testing.md` "What to
  run" maps changes to checks.
- Tests never import from or build `web/`: shared helpers live in
  `test/support/`, the browser E2E's pages in `test/browser/`.
- Durable findings go where they apply — `.agents/gotchas.md` for code,
  `.agents/testing.md` for test/env traps.
- Kill leaked processes by bracket-escaped name: `pkill -f "[w]landr"`.
