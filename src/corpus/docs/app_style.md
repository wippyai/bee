# Application visual style

Read this page before drawing any Bee application. It states the rules every
terminal application follows, and each rule names the
`bee.ui:frame` function that implements it. The
brand book (`docs/ui_brand_book`) explains the intent behind the rules; this page is the
contract. When a rule and a wish conflict, follow the rule.

## 1. Grid

- The unit is one terminal cell. Coordinates are one-based: column 1 is the
  left edge, row 1 the top.
- Column 1 and the last column stay blank except for the selection marker
  `›` in column 1. Content starts at column 2 and ends one column before the
  right edge (`frame.line`, `frame.layout(...).work`).
- Gaps are 1, 2, 4 or 6 cells. Two cells separate side-by-side regions and
  table columns; one row separates stacked regions (`frame.split`,
  `frame.stack`, `frame.grid`).
- No borders around regions. A region is named by a muted uppercase title on
  its first row (`frame.panel`). A full-width `border` rule (`frame.rule`) may
  separate the navigation from the work once per screen. The one exception is
  an overlay (`frame.modal`, `palette.palette`): it floats above the anatomy and
  a `border` box separates it from the screen beneath.

## 2. Anatomy

`frame.layout(painter, tabs, actions)` returns the rows below; draw into them
and nowhere else.

| Row | Region | Function |
|---|---|---|
| 1 | Header: uppercase identity left, muted live summary right | `frame.header` |
| 2 | Tabs, when the application has sections | `frame.tabs` |
| 3 | Blank | — |
| 4 … H−1 | Work area, columns 2 … W−1 (from row 3 without tabs); status uses its last row when supplied | `layout.work` |
| H | Shared footer: actions left, supplementary hints and ? help right | `frame.footer`, `frame.hints` |

Below 6 rows the tabs are omitted and the work area runs from row 2 to H−1;
below 2 rows only the header remains. The footer drops hints before actions
and never splits an item. Help lists every declared action, including unavailable ones.

## 3. Size classes

Layouts change only at these breakpoints (`frame.size(width, height)`). Both
dimensions must reach a class.

| Class | From | Work area (with tabs and actions) |
|---|---|---|
| `narrow` | below 80x24 | identity, selection, one value |
| `compact` | 80x24 | 78x20 |
| `standard` | 120x36 | 118x32 |
| `wide` | 160x48 | 158x44 |

A dashboard shows fewer panels and a list with detail shows the list alone on
`narrow` and `compact`; Enter opens the detail as a second page. `standard` and
`wide` add grid columns and a detail pane beside the list
(`frame.master_detail` splits from 100x24: list 60 cells, detail the rest).

A narrow canvas keeps the identity, the current state and one route forward.
A wider class may add panels, metadata and a detail pane; it never removes
what the smaller class shows. Never scroll a primary workflow horizontally.

## 4. Actions

- Pass buttons to the shared footer on the final row, starting at column 2
  (`frame.footer(painter, status, hints, more, buttons)`). Order: the primary action first, then secondary actions,
  then toggles, then destructive actions last.
- Exactly one enabled button per screen is `primary`: the action Enter
  performs. It is filled: `selection_text(theme)` on
  `selection_background(theme)`. Secondary buttons are
  `accent` text on `surface`. A selected toggle is `active` and filled like the
  primary.
- A button with a key shows it first: `" R Refresh "` (`Button.key`). The key
  and the verb match the footer hint.
- Disabled buttons stay visible in `muted` and record no active hit target.
- Buttons marked `more = true` stay in More at every size. When the bar overflows, primary actions keep space and `F10 More` opens
  the remaining buttons. Arrow keys or Tab select, Enter chooses, Escape
  returns; clicking More and an enabled choice uses the same action path.
- Actions that belong to one row of a list go in the row's menu, not the
  footer: `frame.row_actions(painter, {kind, index, key, actions, selected})`
  beside the row, before `frame.footer`. A right click on the row or
  `Shift+F10` on the selected row opens them at the cell; the footer then
  names `Shift+F10 actions`. A chosen action reaches the app as a press on a
  target of the action's kind carrying the row's index and key, so the
  existing click handler acts on that row. The popup (`bee.ui:popup`) is the one the
  shell uses for its Start, window and desktop menus.
- Destructive work asks first: the footer becomes
  `Stop selected app? Enter confirms · Esc cancels` and the destructive button
  becomes the primary until the choice is made.

## 5. Status and key hints

- The footer is the final row (`frame.footer`). Status appears above it as a
  sentence naming the latest effect or the current state: `Saved count 2`,
  `Waiting for approval`, `Paused`. Actions appear at the left; hints at the right use
  `frame.hints`: key, space, lowercase verb, joined with ` · `.
- Hints and a clickable `? help` occupy the space after the actions. Hints whose
  keys already appear in visible footer buttons are omitted. A narrow
  window drops whole hints before actions; it never wraps or splits an item. Help
  lists the screen's complete declared buttons, tabs and hints, plus the full
  status message.
- Each app owns a `frame.menu()` state. Return `controls = frame.controls(painter)`
  beside rows and hits from the view; call `frame.render(view, menu, preferences)`
  before presenting and `frame.route(menu, event, text_entry)` before app input.
  A consumed event returns nil; the second result requests a redraw. An enabled
  More choice returns a mouse event for the existing app handler. Pass
  `text_entry = true` for editors so typed letters and `?` remain text;
  Help remains available by clicking the footer. Letter shortcuts elsewhere
  accept both cases. Application confirmations still own destructive actions.
- The header summary (`frame.header`) is the live one-line state of the whole
  screen: `Live · 1s · 42 processes`. It is muted and truncated before the
  title.

## 5a. Glyphs

Beside a name or a state word an application may draw one small glyph from
`bee.ui:glyphs`, the single set Bee defines:

| Glyph | Name | Means |
|---|---|---|
| ▣ | `app` | an application |
| ⌁ | `driver` | an agent driver |
| ◫ | `package` | a package, and Bee's platform |
| ⬡ | `hive` | shared by a bee of the hive |
| ◆ | `capability` | one thing an install lets an app do |
| ✓ | `installed` | installed, approved |
| ↑ | `update` | an update is available |
| ◷ | `waiting` | waiting for the person |
| ⇣ | `installing` | on its way |
| ✗ | `removed` | removed, denied |
| ⚠ | `warning` | needs attention |

Rules: draw a glyph in the text role of its row, never in a color of its own
and never as an emoji (no emoji-presentation code points, no variation
selectors); a glyph never replaces its word, it precedes it (`✓ Installed`);
every glyph is one cell wide in `tty.text.width`, which `tests/lua/ui/glyphs_test.lua`
checks; an application adds a glyph to the set in `bee.ui:glyphs` and nowhere
else. The toolkit has no no-Unicode mode, so there is no ASCII fallback.

## 6. Color roles

Use `bee.ui:appearance` roles; never write a hex value in an
application. `appearance.role(theme, name)` resolves a role by name.

| Role | Allowed on |
|---|---|
| `text` | Primary content and values |
| `muted` | Labels, panel titles, axes, units, metadata, key hints, disabled controls, the empty part of a meter |
| `border` | The one navigation rule and graph edges |
| `accent` | Focus, the selected row or tab, the primary action, and the primary data series of a chart |
| `selection_text` | Text drawn on `selection_background(theme)` |
| `ok` | A state word that reports success (`Ready`, `Passed`), and data marks inside a declared healthy range |
| `warn` | A state word that asks for attention (`Degraded`, `Waiting`), and data marks past a declared warning threshold |
| `error` | A state word that reports failure (`Failed`), an inline field error, and data marks past a declared failure threshold |

Rules:

- A status color never appears without the words or numbers that carry the
  same meaning in the same row. `ok`, `warn` and `error` never color a
  whole row, a background, a border or a title.
- `accent` means focus. One screen has one accent selection, one primary
  action and at most one accent data series.
- Charts distinguish series by glyph first and by role second, so the chart
  reads in the `Mono` theme.

## 7. Selection and focus

- A selected row keeps its text, takes `selection_text(theme)` on
  `selection_background(theme)`, and
  carries `›` in column 1 (`frame.row`, `frame.table`). Focus is visible
  without color.
- When another pane owns focus the selection keeps `›` and `accent` text on
  `surface` (`focused = false`).
- The whole row is the mouse target. A selected tab is `selection_text` on
  `accent`; inactive tabs are `muted`.
- Keep a stable key per row (`Table.keys`) so a refresh keeps the selection
  on the same item, and keep the selection visible with `frame.window`.

## 8. Truncation

- Every text run is truncated by display width with `…` (`frame.put`,
  `frame.fit`). Decoration (bars, rules, patterns) is clipped without an
  ellipsis (`frame.clip`).
- Truncate in this order: the header summary, then metadata columns, then the
  flexible column. A table too narrow for its flexible column folds each row
  into `first cell · other cells` (`frame.table`).
- External text passes through `bee.ui:text.bound` with a byte
  ceiling before it reaches the frame.
- Numbers are right-aligned (`Column.align = "right"`) and never truncated;
  shorten their unit instead (`12.4 MiB`, `1.2k`).

## 9. Empty, loading and error states

All three use `frame.empty(painter, y, title, action)` at the top of the
work area: what is absent or wrong on the first row, the next useful action on
the row below it.

A view states that something is absent only after a read answered with
nothing. Until then its list is unread: the view shows the loading row and
leaves counts out of the header. A read that fails shows the error row.

| State | First row | Second row |
|---|---|---|
| Loading | `Loading processes from this workspace` | `Esc close` |
| Empty | `No runs yet` | `R start a run` |
| Error | `Could not read memory statistics` | `R retry · the rest of the screen stays live` |
| Unavailable | `Node disconnected` | `Retrying every 5s · Esc close` |

A panel that fails keeps its title and shows its own
`frame.empty(painter, y, title, action, area)` bounded to its rectangle; the
other panels stay live. A missing sample in a chart is a gap,
never a zero.

## 10. Mouse targets

- Every target is recorded while drawing (`frame.add_hit`, or implicitly by
  `frame.row`, `frame.table`, `frame.tabs`, `frame.button`, `frame.field`) and
  resolved with `frame.hit(hits, x, y)`.
- Rows span the full width. Buttons and tabs span their padded label. A
  target is at least one row high and three cells wide.
- Every mouse action has a keyboard route with the same verb, and every
  button's key is listed in the footer hints.
- The desktop owns copy and paste, so an app needs no copy code of its own.
  A left drag inside a window selects its text and copies it on release; a
  click without motion reaches the app as a press and a release, so the
  app's own double clicks work. Alt+Q labels the copyable tokens of the
  focused window (paths, URLs, SHAs, UUIDs, ids, quoted text, code blocks,
  error lines) and Alt+C opens copy mode over its text. Shift
  and a drag is the terminal's own selection. An app whose surface uses left
  drags itself declares `meta.application.drags: true` and receives every
  pointer event as it comes. Paste arrives as one `paste` event with the
  whole text, newlines included; a text field inserts it at the cursor.
- Keep Alt+Q and Alt+C free: the desktop takes them before the app.

## 11. Archetypes

Pick the archetype that matches the request, then fill it. Coordinates below
are the `compact` class (80x24) unless marked.

### List and detail

A collection of items with properties. `frame.table` for the list; on
`standard` and `wide` a detail pane beside it through
`frame.master_detail` (or `frame.split(work, {40, 0})`) with `frame.panel` and
label/value lines.

```
 PROCESSES                                          Live · 1s · 42 processes
  Processes   Services

 NAME                                   STATE      STEPS   DETAIL
› bee.host:main                          running       96   PID    0x0017
  bee.desktop.service:main                       idle          16   Host   workers
  bee.apps:broker                running       70   Steps  96
 ...
  Pause    Sort: name    Stop app
 3 selected                          ↑↓ select · Tab switch · Esc close
```

The `DETAIL` pane appears only from `standard`; on `compact` Enter opens the
detail as a second page and Esc returns.

### Dashboard grid

Several independent measurements. `frame.grid(work, columns, rows)` with the
column and row counts the size class leaves room for; each cell is a `frame.panel` holding one
visualization. The most important panel is first in reading order. Stat tiles
(`viz.tiles`) take the first three work rows above the grid. The toolkit
document in the agent corpus shows tested visualization calls and compact
examples for composing them into a screen.

```
 SYSTEM                                             Live · 1s · 3 alerts

 HEAP                    12.4 MiB    SCHEDULER            840/s
 ▁▂▂▃▄▅▅▆▆▇█▇▆▅▅▄▃▃▂▂▃▄▅▆▇█▇▆▅▄    ▃▃▄▄▅▅▆▆▅▅▄▄▃▃▄▅▆▇▇▆▅▄▃▃▂▃▄

 PROCESSES BY STATE                  QUEUE
 running  ██████████████▌  31        ▏0     ▁ ▁ ▂ ▃ ▂ ▁
 idle     █████▎           11
  Pause    Refresh
 Sampled 1s ago                       P pause · R refresh · Esc close
```

### Form

Values the user edits. One `frame.field` per row, labels padded to the
longest label, the selected field is the edited one, errors inline after
` · ` in the `error` role, the primary action is `Save`.

```
 NEW SERVICE

 Name      billing
›Port      99999 · must be below 65536
 Restart   automatic

  Save    Cancel
 Port is invalid                        ↑↓ field · Enter edit · Esc cancel
```

### Wizard

A task in ordered steps. `frame.steps` on row 3 (under the header, or under
the tabs row when present) shows progress; the work area holds the current
step's form or review; the primary action is `Next`, `Back` is secondary, and
the last step's primary names the effect (`Deliver`).

```
 DELIVER APPLICATION
  ✓ Source  ›  2 Review  ›  3 Deliver

 Review
 Entries   3 process.lua · 1 library.lua
 Verdict   ready

  Next    Back    Cancel
 Step 2 of 3                              Enter next · Esc cancel
```

On a narrow canvas the strip folds to ` Step 2/3 Review `.

### Log and stream

An append-only sequence. `frame.row` per line in a `frame.window` pinned to
the newest line; the header summary says whether the view follows; a selected
line stops following. Keep at most the lines the window can show plus a
bounded history (`viz.series` for numbers, a fixed-size list for lines);
never grow without bound.

```
 BUILD LOG                                         Following · 1,204 lines

 18:02:11  compile  bee.ui:frame
 18:02:12  lint     507 entries, 0 errors
›18:02:14  test     frame_test 11 passed
  Follow    Clear
 Paused at line 1,203                      ↑↓ scroll · F follow · Esc close
```

### Log viewer and browsers

Streaming logs, thread transcripts, workspace and database browsers.
`frame.log` draws a virtualized window of lines with a highlighted search
`query`; the process owns the line list, the offset and the follow flag.
`frame.tree` draws a flattened, already-filtered tree (the process owns which
nodes are expanded) and `frame.kv` a key-value inspector for the selected
node, side by side through `frame.split(work, {40, 0})`. Rows carry hit kinds
`log`, `tree` and `kv`.

### Deploy and CI board

A row of headline numbers, a table of runs and a pipeline. `viz.tiles` on top,
`frame.table` with `frame.badge` beside the state word, `viz.timeline` for what
ran when, `viz.graph` for stage dependencies, `viz.progress` with `eta` for a
running stage and `viz.spinner` for work in flight. Result history by attempt
is `viz.candles` (range and open/close) or `viz.scatter` (score against cost).

### Inbox and approvals

Who asked, from which bee, for what, by when. `frame.table` with columns
`From`, `Bee`, `Request`, `Due`; `frame.kv` for the selected request's
details; primary action `Approve`, destructive `Deny` last; `frame.toast`
confirms the committed decision.

### Topology and hierarchy

`diagram.mesh` for nodes at chosen positions (hosting node per workspace,
one layout across many bees) with braille-routed edges; `viz.graph` for a
layered flow or durable workflow; `diagram.treemap` for sizes (disk, rows,
tokens); `diagram.flame` for a call tree or a workflow's step durations.

### Overlays

`frame.modal(painter, width, height, title)` returns the inner rectangle for a
confirmation or form; `palette.palette` (`bee.ui:palette`) draws the command
palette from a query and the choices the process filtered with
`palette.ranked` or `palette.fuzzy`; `frame.toast` shows
one transient row and the process decides when to stop drawing it. Esc
dismisses every overlay.

### Monitor with live charts

A measurement over time. A top row of stat tiles, then one large chart, then
a table of the items behind it. The redraw cadence is fixed (1 s by default)
and stated in the header summary; data arriving faster is buffered, not
drawn. Draw it with `viz.tiles`, `viz.line` and `frame.table` (section 12).

```
 MONITOR                                                          Live · 1s

 HEAP                GOROUTINES          GC                  QUEUE
 12.4 MiB ▲0.8       214                 38                  0
 ▂▃▄▅▆▇█▇▆▅▄▃▂▂▃▄▅▆  ▅▅▅▅▆▆▆▆▅▅▅▅▆▆▆▆▆▆  ▁▁▂▂▃▃▄▄▅▅▆▆▇▇██▇▇  ▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁▁

 HEAP                                                              12.4 MiB
 16 MiB ┤  ⢀⡴⠚⠉⠙⠲⣄            ⢀⡴⠚⠉⠙⢦⡀
        │ ⣠⠏     ⠘⢦⡀         ⣰⠋     ⠙⢦
  0 MiB ┤          ⠳⣄      ⢀⡞⠁       ⠈⠳⡄
        └──────────────────────────────────
         -60s                           now

 PROCESS                                    STATE          STEPS
› bee.host:main                              running           96
  Enter Refresh   P Pause
 Sampled 1s ago                          Enter refresh · P pause · Esc close
```

### Reference applications

Each archetype above has a copyable screen in the corpus topic `reference_apps`
(start with `reference_apps/index`): `deploy_board`, `ci_bench`, `inbox`,
`log_viewer`, `topology`, `workflow`, `metrics`, `deploy_form` (wizard on the
forms kit) and `overlays` (palette, confirmation modal, toast). They use only
the public `frame`, `viz`, `diagram` and `forms` libraries and keep state in a
model the application owns.

## 12. Visualizations

The visualization kit is `bee.ui.viz:viz`. Choose by the question:

| Question | Function |
|---|---|
| How is one value moving? | `viz.sparkline` |
| How did values change over a window? | `viz.line` (area with `area = true`) |
| How do categories compare? | `viz.bars` (horizontal), `viz.columns` (vertical) |
| What is each category made of? | `viz.stacked` |
| How are values distributed? | `viz.histogram` |
| Where is activity concentrated in two dimensions? | `viz.heatmap` |
| Which of many items pass or fail? | `viz.waffle` beside the counts in words |
| How full is one capacity or how far is one task? | `viz.gauge`, `viz.progress` |
| What are the headline numbers? | `viz.tiles` |
| How do rows compare inside a table? | `viz.bar_cell` in a `frame.table` column |
| What ran when? | `viz.timeline` |
| How are nodes connected? | `viz.graph` (layered), `diagram.mesh` (placed nodes) |
| How do two measures relate, point by point? | `viz.scatter` |
| What was the range or open/close of each attempt? | `viz.candles` |
| How full is one capacity, compactly? | `viz.ring` |
| What share of the whole is each part? | `viz.stacked` with `percent = true`, `diagram.treemap` |
| Where did the time go in a call tree? | `diagram.flame` |
| Is work in flight? | `viz.spinner`, `viz.progress` with `eta` |
| How do I keep a live series bounded? | `viz.series`, `viz.push`, `viz.values`, `viz.cadence`, `viz.due` |

Chart rules:

- Every chart has a `frame.panel` title naming the measure (`HEAP`), the
  latest value in the panel summary, axis labels at the minimum and maximum
  with units, and the time window on the axis (`-60s … now`).
- The primary series is `accent` and solid; the second and third series use
  `text` and `muted` and are dotted. At most three series share one chart;
  stacked segments use the shades `█ ▓ ▒ ░` with a legend row.
- A missing sample is `viz.GAP` and draws as a gap (`·` in a sparkline).
- Thresholds are declared values (`warn`, `error` on `viz.Scale` and
  `viz.Meter`); marks past them take the status role and the numeric value
  stays printed.
- Heatmap intensity uses the shades `░ ▒ ▓ █` of one role, zero is a muted
  `·`. A status grid (`viz.waffle`) packs two items per cell and is always
  accompanied by the counts in words (`500 tests · 463 passed · 37 failed`).
- Graphs are small topologies (up to `viz.GRAPH_NODES` nodes) laid out left
  to right by dependency; edges are `border` lines ending in `▸`, a node's dot
  carries its status role and its label and note carry the words.
- Charts draw inside the rectangle they are given and never outside it; they
  hold no state between frames. Live state lives in a `viz.series` owned by
  the process, pushed on each sample and read in the pure view; a
  `viz.cadence` decides when the process repaints.

## 13. Acceptance

Test every view at the three breakpoints plus one narrow size: exact row
count, exact display width for every row, every hit inside the canvas, and the
identity, the current state and the primary action visible at each class.

The folder picker `bee.ui.picker:folder` pages the admitted roots and their
folders through `bee.node.binding:roots` and `folders` (see
`docs/workspace_catalog`). A root reference stays the identifier; a display
label grants no access.
