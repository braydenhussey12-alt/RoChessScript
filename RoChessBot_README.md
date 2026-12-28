# RoChess Bot (v1.1.1)

Roblox script for **RoChess!** by 1 Elo Chess (PlaceId `130878180532794`). It plays **RoChess!** games for you: bot games (unrated practice against the game's own AI bots, Beginner through Master) and online/rated games.

| File | What it is |
| --- | --- |
| `RoChessBot.lua` | The script. Paste it into your executor (or copy into a `loadstring` / LocalScript). |
| `RoChessBot_README.md` | This file. |

> Use at your own risk. It is an automation script for a Roblox experience and may break when the game updates.

---

## Session handling (no filter)

The old bot-only filter has been removed. The script plays **any live game session** the client exposes through `App.session`:

- `session.kind == "bot"` (bot games), `session.kind == "online"` (rated/online games) and unknown kinds are all played.
- Human/rated flags on a session (`rated`, `ranked`, `vsHuman`, `opponentIsHuman`, `isBot == false`) are no longer checked and never block play.
- The window badge shows the session state: `BOT GAME`, `ONLINE GAME`, `GAME ACTIVE` (unknown kind) or `IDLE` (no session).
- While a session is active the script thinks, draws the hint arrow and (with Auto Play on) sends the best move. When the game is over or there is no session, it waits for the next game.
- Every think and every send still re-checks that the same session is still live: if the session changes mid-think, the stale move is discarded instead of being sent to the new game.
- The script never starts games by itself and never touches the rated queue remote.

---

## Quick start

1. Open RoChess! and wait until the lobby has loaded.
2. Paste the contents of `RoChessBot.lua` into your executor and run it.
3. Start any game (against a bot or online). No need to start it from the script.
4. The window shows the game and **Auto Play** moves for you automatically. You can also press **End** to toggle Auto Play.

If the game modules were not loaded yet when you executed the script (for example you ran it in the lobby before the chess client finished loading), the script retries loading once per second and picks up the first game automatically.

---

## The window

Drag the title bar to move it, press **-** / **+** to collapse or expand it.

| Control | What it does |
| --- | --- |
| Status card + badge | Current state, e.g. `Waiting for opponent`, `Thinking...`, `Played d2d4 ...`, and the badge (`IDLE`, `BOT GAME`, `ONLINE GAME`, `GAME ACTIVE`). |
| Info lines | Current game (kind, color, ply), engine source for the last search, best move found, and move counters. |
| **Auto Play: ON/OFF** | When ON, the script sends the best move after the think + delay. When OFF, it only thinks and (if Arrow is ON) draws the hint arrow. Also toggled with the **End** key. |
| **Think Now** | Recomputes for the current position right away and plays immediately. |
| **Arrow: ON/OFF** | Draws the engine's suggested move on the game board with the game's own `board:setArrow("best", ...)` (green), or clears it. |
| **Engine: ...** | Cycles the move source: `Auto: Vortex, then built-in` -> `Built-in engine only` -> `Game engine only`. |
| **Think: 0.4s / 0.8s / 1.5s / 2.5s / 4.0s** | How long to let the engine search per move. Default 1.5 s. |
| **Delay: 0.15s / 0.40s / 0.80s / 1.50s** | Pause between finding the move and sending it, so moves look less instant. Default 0.40 s. |
| Activity log (4 lines) | Newest events with timestamps (`Best ...`, `Played ...`, warnings). |
| **Copy FEN** | Copies the current position FEN (or the start position when no game is active). |
| **Copy Report** | Copies a diagnostic report (session state, modules found, settings, stats, activity) to clipboard and `RoChessBot_report.txt`, and prints it to the console. |
| **Unload** | Stops the script, clears the arrow and destroys the window. `_G.RoChessBot.unload()` does the same. |

Re-executing the script unloads the previous instance first, so you can just run it again after an update. If the copy is incomplete, it refuses to start with a single console message instead of spamming errors, and leaves any previous instance running.

### Error hardening (v1.1.1)

- Session classification lives in one helper defined before anything can call it.
- At startup the script checks its internal helpers; a cut-off or half-edited copy logs `Startup aborted - internal functions missing: ...` once and does not start the UI or tick loop.
- `Bot.tick` and `UI.render` are each isolated with `pcall`, so a failure in one cannot kill the loop or the other. Repeated errors are rate-limited in the console and the loop slows down while errors persist.
- UI button and **End** key handlers guard against post-unload renders.

---

## Engine modes

| Mode | Behaviour |
| --- | --- |
| `Auto` (default) | Uses the game's own engine first: `VortexBot.analyse(fen, {}, thinkSeconds, 12)` -> `Bot.analyse` (if the game exposes it) -> `Bot.think(startFen, ucis, { rating = 2500 }, {})`. If the game engines are missing or return an illegal move, falls back to the built-in engine. |
| `Built-in engine only` | Self-contained 0x88 alpha-beta search (iterative deepening, quiescence, transposition table, piece-square evaluation) bundled in the script. Search depth scales with Think time: about depth 3 at 0.4 s up to depth 8 at 4.0 s. |
| `Game engine only` | Only the game's own engine modules; if they fail or return an illegal move the script shows an error status and retries instead of using the built-in engine. |

Every engine move is validated against the script's own legal move generator before it is accepted (promotion suffixes, UCI normalisation, etc.). All three modes work in any game session.

---

## How moves are sent

Moves are sent through the game's own client path, trying the safest call first and verifying that the game actually applied the move (`#session.ucis` increased) before reporting success:

1. `App.onBoardMove(fromIndex, toIndex, promoCode, true)` (as a local player move), then with `false`.
2. `App.playMove(uci)`.
3. Same calls with the game index mapping variant if it differs from the 64-square mapping.
4. `board.onMove(fromIndex, toIndex[, promo])` / `board:onMove(...)` and algebraic variants.
5. For promotions, if the game opened its promotion picker instead of applying the move, the script scans the popup for the queen/rook/bishop/knight button and fires it.

If the opponent has not replied yet the script waits (it never sends twice for the same position). If a position changes while browsing history (`viewPly` differs from the move count), thinking pauses until you return to the live position. After 3 failed send attempts it rethinks and tries again.

---

## Console API

`_G.RoChessBot` is available while the script is loaded:

| Member | Description |
| --- | --- |
| `version`, `botOnly` | `"1.1.1"`, `false`. |
| `getState()` | Snapshot table: `version`, `botOnly`, `kind` (`"none"`, `"bot"`, `"online"`, `"other"`), `status`, `detail`, `tone`, `best`, `movesPlayed`, `gameCount`, `errors`, `activity`, ... |
| `getReport()` | The diagnostic report string. |
| `setAuto(bool)` / `toggleAuto()` | Auto Play on/off (same as the button / **End** key). |
| `setShowArrow(bool)` / `toggleArrow()` | Hint arrow on/off. |
| `setEngine(nameOrIndex)` / `cycleEngine()` | `"auto"`, `"builtin"`, `"game"` or 1-3. |
| `setThink(secondsOrIndex)` / `cycleThink()` | Nearest of 0.4 / 0.8 / 1.5 / 2.5 / 4.0, or index 1-5. |
| `setDelay(secondsOrIndex)` / `cycleDelay()` | Nearest of 0.15 / 0.4 / 0.8 / 1.5, or index 1-4. |
| `think()` | Recompute and play now (any live game). |
| `copyFen()` / `copyReport()` | Same as the buttons. |
| `unload()` | Stop everything and remove the UI. |

Example: `_G.RoChessBot.setEngine("builtin"); _G.RoChessBot.setThink(4.0)`.

---

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| Window says `Waiting for a game` | Start any game (against a bot or online). The script intentionally has no queue button. |
| Badge shows `IDLE` | No live session (`App.session` is nil). Start a game and the script picks it up automatically. |
| `Waiting for RoChess...` | The chess client modules were not loaded yet (for example you ran the script in the lobby). Wait: it retries once per second, or execute the script again after entering a game. |
| `Startup aborted - internal functions missing: ...` | The file copy is incomplete or cut off. Copy the whole of `RoChessBot.lua` again from disk and run it; the script refuses to start a half-built copy. |
| `No move found - retrying` | The selected engine failed or returned an illegal move. Switch Engine to `Auto` or `Built-in engine only`; the game's engine API may have changed. |
| Game is showing an old position / you clicked back in history | Return to the live position; thinking resumes automatically. |
| Need details for a bug report | Press **Copy Report** (includes module availability, session state and recent activity). |

---

## Verification

The deliverable was tested with a mocked Roblox runtime and a mocked RoChess client bridge:

- Built-in engine unit tests: 49 passed, 0 failed (move generation, perft-style positions, castling, en passant, promotion, mate detection, FEN round-trips, MVV-LVA, alpha-beta).
- Integration tests (v1.0.0): 111 passed, 0 failed (engine fallbacks, transport fallbacks and retries, promotion popup handling, hint-only mode, pause/resume, UI buttons, keys, API, unload).
- Filter-removal smoke tests (v1.1.1): 29 passed, 0 failed (online/unknown/flagged sessions auto-play, think and Copy FEN allowed, badge states, mid-think session switch, return to idle, unload, zero runtime errors).
- Hardening tests (v1.1.1): 23 passed, 0 failed (tick error isolation, backoff and log rate-limit, render failure isolation, recovery and play after failures, UI buttons, unload, zero uncaught runtime errors).
- Startup integrity test (v1.1.1): 7 passed, 0 failed (a copy missing `Bridge.classify` aborts with one clean message, no UI and no tick error loop).
- UI render failure test (v1.1.1): 7 passed, 0 failed (a throwing `UI.render` is caught, the bot still computes and plays, render errors are throttled, unload stays clean).
- `luau-compile --binary` succeeds with no syntax errors.
