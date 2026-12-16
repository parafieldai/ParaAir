# ParaAir app design

Last updated: 2026-12-16

The Mac app's interface language is **Air**: the system's own controls, a paper airplane over a quiet valley, and few
words. Its values live in `macOS/App/AirStyle.swift`, the valley in `AirScene.swift` and the short wording in
`HomeGlance.swift`; this page says what they are for.

## Principles

1. **One question, one answer.** A screen leads with what it is, how it is and the one thing to do. What is set once has a
   page in Settings; what goes wrong is one line that opens its own sheet. Nothing unfolds into a wall.
2. **Native first.** Buttons, switches, pickers and menus are the system's. They follow its accent, contrast, transparency
   and motion settings without any work here.
3. **Short, never vague.** Buttons are one or two words, with a symbol where it helps. The full name is the tooltip and what
   VoiceOver reads (`AirButton`).
4. **Nothing is lost.** Shortening changes what is shown first, never what the app can say or do. `checkGlance` in
   `macOS/Tests/UISnapshots.swift` fails if a state, notice or action can't be reached.

## The wording layer

`HomePresentation` decides the state, the actions and the full wording, and is unchanged by design work. `HomeGlance` turns
it into a title of a few words, at most one short line, and the full text behind "Details". Wording it doesn't know passes
through: a new state shows its own title and first sentence. Give a new state or notice its short form there.

## Liquid Glass

Glass is for what floats and acts, as Apple's materials guidance asks: a view's main buttons (`airProminent`, `airGlass`),
the toolbar and the menu bar panel's menu button (and the system's own sidebar). Content never is: rows sit on flat cards (`AirRows`, `AirSection`) and
buttons among them are bordered capsules (`airOutline`). Only the main action carries the tint. In a window behind another, where the
system greys glass, the main button is drawn flat in its colour instead, so it can still be read beside Finder. Before macOS 26 the same
styles draw the standard bordered buttons. The menu bar panel paints no background, so the system's own material shows.

## The valley

`AirScene` is ParaAir's signature. Its weather is the state, beside the symbol and words that also say it:

| Mood | When | Sky |
| --- | --- | --- |
| `good` | Connected | Clear sage; the plane flies high with a trail |
| `attention` | Something to do | Amber dawn |
| `problem` | Something is wrong | Rose dusk |
| `calm` | Not connected, checking | Mist |

Light mode is day and dark mode is night. The home window and setup show it above their words, under the toolbar; the menu bar panel
shows it as a small tile; both windows show more of it the less they have to say. The valley is drawn in code, so it is sharp at
every size and needs no image. It is drawn once per size and mood: nothing in it loops.

## Where things live

- **Home window**: the drive's name, state and one action, at the bottom; the valley takes whatever room is left, so no state
  leaves an empty part. More drives are rows. Notices are one line: one goes to its page or its sheet, several are counted.
- **Sheets** (`AirSheet`) hold one task and are as tall as it is: why a drive can't connect and the steps to fix it, what needs
  attention, adding storage, choosing a plan, a new agent login (name, folder, access, then its token once).
- **Settings** (`SettingsView`): a sidebar and one topic per page: General, Drive, Account, Plan, Members (teams), Agent Logins
  (owners and admins), My Storage, Advanced, Help. A row is a name, at most one line about it, and its control.
  `HomeActions.openSettings` opens a page.
- **Menu bar panel**: state, action, drives, and one line for what needs attention. Its menu is Settings, updates, help, Quit.
- **Adding storage** (`AddStorageSheet`): which kind, signing in where the provider has that, then only what is still needed.
  Directions sit behind "Where to find these" (`AirHint`), and what most people never change behind More options.
- **Plans**: one price per card, for the period the switch shows; the yearly saving is said once beside the switch. The terms
  and the consent before payment are the service's words and are never shortened.

## Setup

`SetupView` gives each of `HomePresentation`'s steps a screen: Welcome (once), Turn on ParaAir, Where are your files?, ParaAir
Cloud sign-in in the same window, Create your drive, and the last steps of a new drive (Login Items, the free trial). The
question, its answer and the progress dots sit together at the bottom, under the valley.

## Colour and type

Text uses the system's label colours. `accent` is the mark's sage (white on it is 5:1 or more), for the main action, switches
and meters. `good`, `attention` and `problem` colour symbols only. Type is San Francisco in the system's text styles;
`airDisplay` (semibold, tracked in by 1.8%) is for a name or a screen's title.

## Space

A 4-point scale (`Air.Space`). The window's margin is 28 pt and sections are 28 pt apart; a name and its state are 10 pt apart
and the action 28 pt below them. Cards have 18 pt insets, 16 pt corners and rows at least 52 pt high. A row's symbol has a
fixed 20 pt column and a 10 pt gap (`AirRowSymbol`), and hairlines start at the text. A form's label sits above its field.
Settings' pages are at most 520 pt wide.

## Motion

Springs without bounce (`AirMotion.settle`, 0.35 s), so anything under way can be reversed. What opens comes from under what
opened it; setup's next screen comes from the right. The plane glides in once when a window opens and climbs when the drive
connects. Nothing loops, so an open window is idle. Under Reduce Motion things only fade.

## Verifying

`scripts/render-ui-snapshots.sh` renders every screen offscreen in light and dark and runs the presentation checks. An
offscreen bitmap can't draw Liquid Glass, so captures show bordered buttons in its place (`airAmbientMotion`); look at glass
in the running app.
