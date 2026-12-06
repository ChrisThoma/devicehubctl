# devicehubctl

![devicehubctl: fold, rotate and tap iOS simulators from the terminal](https://individuation.dev/projects/devicehubctl/share-card.png)

Fold, unfold and rotate iOS simulators from the command line, sweep an iPhone
Duo's hinge to any angle, and read, tap, long-press, drag or type on what's on
their screen, through Xcode 27's DeviceHub.

```sh
devicehubctl <udid> pose open        # iPhone Duo: closed, partial or open
devicehubctl <udid> hinge 60         # or any angle from 0 to 180
devicehubctl <udid> rotate           # 90° right
devicehubctl <udid> state            # hinge angle, live display, orientation
devicehubctl <udid> tree             # what's on the device's screen
devicehubctl <udid> tap "Continue"   # tap it
devicehubctl <udid> type "Hello"     # type into the focused field
devicehubctl <udid> split Settings   # Split View on the Duo
```

More about it:
[individuation.dev/projects/devicehubctl](https://individuation.dev/projects/devicehubctl/).

Guides:
[How to test an app on the iPhone Duo simulator](https://individuation.dev/guides/test-apps-on-the-iphone-duo-simulator/)
covers each pose, screenshots of each display, and when to use devicehubctl or
Claude Code Desktop's simulator pane.
[iPhone Duo screen sizes, size classes and hinge angles](https://individuation.dev/guides/iphone-duo-screen-sizes/)
has the numbers an app sees in each pose, measured with devicehubctl.

## Why

In Xcode 27, DeviceHub replaced Simulator.app, and the only way to change an
iPhone Duo simulator's pose is the buttons under the device in its window. `simctl`
has no command for poses or rotation, DeviceHub has no AppleScript dictionary, and
System Events can't see its UI. That leaves scripts, CI and coding agents with no
way to test the inner display without a person clicking.

The macOS accessibility API, called directly, does see DeviceHub's window.
`devicehubctl` finds the window showing a simulator and presses the same buttons a
person would.

The same window holds the simulated device's own accessibility tree, so
`devicehubctl` can also list and tap what's on screen. That matters on the iPhone
Duo, where idb, and the simulator MCP servers built on it, can't read the screen.

## Requirements

- macOS with Xcode 27.1 or later (DeviceHub). Tested with Xcode 27.1 and the
  iOS 27.1 iPhone Duo simulator.
- DeviceHub running (`open -a DeviceHub`) and the simulator booted.
- Accessibility access for the app you run it from (Terminal, iTerm, your
  editor) in System Settings > Privacy & Security > Accessibility.
- An unlocked screen. While the Mac is locked, DeviceHub hides its windows from
  the accessibility API, and `devicehubctl` says so.

## Install

```sh
git clone https://github.com/ChrisThoma/devicehubctl.git
cd devicehubctl
swift build -c release
cp .build/release/devicehubctl /usr/local/bin/
```

## Commands

| Command | What it does |
| --- | --- |
| `devicehubctl <udid> pose closed\|partial\|open` | Fold or unfold an iPhone Duo |
| `devicehubctl <udid> hinge <degrees> [seconds] [--fade\|--continuous]` | Sweep a Duo's hinge to any angle from 0 to 180 |
| `devicehubctl <udid> hinge timeline <degrees>[:<seconds>[:<hold>]] ...` | Run several sweeps in a row. Each adds about 0.6 s |
| `devicehubctl <udid> hinge replay fast\|medium\|slow [open\|close\|both]` | Play a fold recorded from a real Duo |
| `devicehubctl <udid> rotate [times]` | Rotate right, 90° each time. After a `hinge` sweep, it sweeps back to that angle |
| `devicehubctl <udid> state` | The hinge angle, status and orientation apps have, DeviceHub's own hinge angle, and which display is live |
| `devicehubctl <udid> controls` | List the buttons under the device |
| `devicehubctl <udid> press "<label>"` | Press one of them, e.g. `Home` |
| `devicehubctl <udid> tree` | List what's on the screen: role, label, value (what VoiceOver speaks, e.g. `3 times` for a stepper), identifier |
| `devicehubctl <udid> tap "<label or id>"` | Tap something `tree` listed. `"<label>#2"` picks the second of several; a part of a comma-joined row label (`"Bay Leaf Wish"`) works when nothing has it as its whole label |
| `devicehubctl <udid> type "<text>"` | Type into the focused field with the on-screen keyboard |
| `devicehubctl <udid> longpress "<label or id>" [seconds]` | Touch and hold it, 1.2 seconds unless you say otherwise |
| `devicehubctl <udid> split "<icon>" [<bundle id>]` | Open a Home Screen app in Split View, and launch another app beside it |
| `devicehubctl <udid> resize <width> <height> [<x> <y>]` | Set the device's DeviceHub window size in points, and where it sits with x and y. A bigger window records the device at more pixels |
| `devicehubctl <udid> touch <x> <y> [<x> <y> ...] [seconds]` | Touch a point, 0.1 seconds unless you say otherwise. Several points are touched in turn, 0.3 s apart |
| `devicehubctl <udid> drag <x1> <y1> <x2> <y2> [seconds]` | Drag from one point to another, 0.5 seconds unless you say otherwise |
| `devicehubctl <udid> pinch <x> <y> <from> <to> [seconds]` | Pinch with two fingers level with each other, centred on `x y`. The gap between them goes from `from` to `to`, as fractions of the screenshot's width: `pinch 0.5 0.5 0.1 0.5` zooms in, `pinch 0.5 0.5 0.5 0.1` zooms out. 0.6 seconds unless you say otherwise |
| `devicehubctl <udid> twofinger <ax> <ay> <bx> <by> <ax2> <ay2> <bx2> <by2> [seconds]` | Two fingers, one moving from `a` to `a2` and the other from `b` to `b2`, in straight lines over the same time: a two-finger pan, or a rotation (`twofinger 0.25 0.4 0.55 0.4 0.4 0.3 0.4 0.5` turns about 90° clockwise) |
| `devicehubctl <udid> fingers <n> tap <x> <y> [times]` | Tap with 1 to 10 fingers at once, in a row 60 points apart centred on `x y`. `times` taps up to 5 times, 0.25 s apart. `fingers 3 tap 0.5 0.6` with a text field focused opens iOS's Undo/Cut/Copy/Paste bar |
| `devicehubctl <udid> fingers <n> swipe <x1> <y1> <x2> <y2> [seconds]` | Swipe a row of fingers together from one centre to another, 0.4 seconds unless you say otherwise |
| `devicehubctl <udid> fingers <n> pinch <x> <y> <from> <to> [seconds [degrees]]` | Fingers evenly round a circle centred on `x y`, its width going from `from` to `to` as fractions of the screenshot's width: a three-finger pinch, or a five-finger one. With `degrees` the circle turns clockwise as it grows, so the fingers spiral. 0.6 seconds unless you say otherwise |
| `devicehubctl <udid> fingers <n> rotate <x> <y> <width> <degrees> [seconds]` | Fingers round a circle `width` wide, travelling along it by `degrees` clockwise (negative turns the other way). The gap between them holds, so an app sees a rotation with a scale of 1. 0.8 seconds unless you say otherwise |
| `devicehubctl <udid> fingers path "<x,y x,y ...>" ["<x,y ...>" ...] [seconds]` | One quoted list of waypoints per finger, 1 to 10 fingers. Each finger follows a smooth curve through its points at an even speed, and all of them start and lift together. With one finger it's a curved drag. 0.8 seconds unless you say otherwise |
| `devicehubctl <udid> fingers script <file\|->` | Any motion as frames, one per line: `<seconds> x y [x y ...]`. The fingers go down at the first line and lift at the last, and every line has the same number of them. Generate it from a script for a signature, a spiral or a recorded gesture |
| `devicehubctl <udid> play <file\|-> [--t0 <epoch>]` | Run a timed script of touches and drags over one connection, so they land on one clock (a separate `touch` run takes 3 to 4 s). Lines are `<at> <x> <y> [hold]` or `<at> drag <x1> <y1> <x2> <y2> [seconds [rest]]`; `rest` holds still before the lift so a scroll doesn't fling. `--t0` starts the clock at an epoch, so a take can be split around other commands. Prints when each one lands |
| `devicehubctl <udid> adjust "<label>" up\|down [times]` | Step a slider or adjustable control by its label, one VoiceOver step at a time |

`<udid>` comes from `xcrun simctl list devices`. You can pass `booted` when exactly
one simulator is booted. With more than one, it refuses rather than guess.

If no DeviceHub window shows the simulator, `devicehubctl` first reuses a window
left on a simulator that isn't booted, and otherwise opens a new window, rather
than switching one you or another tool are looking at.

### Several simulators at once

Each simulator gets its own DeviceHub window, matched by UDID, so two simulators
with the same name never get mixed up. Runs from different terminals or agents
take turns only while one opens or switches a window; taps, touches, folds and
reads don't wait for each other.

With several devices open, DeviceHub sometimes leaves a window's screen tree
empty. When `tree` or `tap` find it empty, `devicehubctl` briefly shows a
shut-down simulator in that window and switches back, which brings it back. The
running simulator isn't touched.

Two DeviceHub behaviors to know about:

- **Closing a DeviceHub window shuts down the simulator it shows,** and quitting
  DeviceHub shuts down all of them.
- **DeviceHub's accessibility interface can stop answering** even while the app
  is idle. `devicehubctl` says so when it happens. Quitting and reopening
  DeviceHub fixes it, then boot the simulators again.

### iPhone Duo screenshots

The Duo has two displays. Name the one you want:

```sh
xcrun simctl io <udid> screenshot --display=1 outer.png   # live when closed
xcrun simctl io <udid> screenshot --display=3 inner.png   # live when partially open or open
```

The display that isn't live captures black. `pose` returns once the fold has
landed and the screen tree has filled in, and prints how long that took: usually
3 to 5 seconds, 15 or more just after a boot or on a busy Mac. A screenshot taken
right after it shows the new pose.

### Any hinge angle

DeviceHub's pose buttons stop at three angles: closed, partially open and open.
`hinge` moves a Duo's hinge to any angle from 0 to 180 degrees, over as many
seconds as you give it, through SpringBoard's own test service. Apps get the same
`UIHingeInteraction` updates, status changes and display hand-off they get from a
real fold.

```sh
devicehubctl <udid> hinge 60                      # sweep to 60 degrees over 2 s
devicehubctl <udid> hinge 180 8                   # open slowly, over 8 s
devicehubctl <udid> hinge timeline 120:1 60:1:3 180:2   # hold 3 s at 60 on the way
devicehubctl <udid> hinge replay medium           # a fold recorded from a real Duo
```

A timeline step is `degrees[:seconds[:hold]]`, and each step adds about 0.6 s. A
sweep with 0 seconds still takes about 0.3 s, and a sweep can't be reversed
partway. `hinge replay` returns at once, before the fold has finished. Apps get an
update for each degree moved, and none during a hold.

Which display is live after a sweep depends on where it started, so screenshot
both before you rely on one. From 180 to 60 degrees the outer display took over,
with `--fade`, `--continuous` or neither. From 120 to 60 with no flag the inner
one stayed live.

The angle stays where the sweep left it until DeviceHub moves the hinge. DeviceHub
doesn't see sweeps, so a `pose` afterwards starts from DeviceHub's own last angle.

DeviceHub's rotate moves the hinge too. On a Duo, orientation reaches SpringBoard
as a device pose that carries the hinge angle, and DeviceHub sends its own angle
with it. So `rotate` after a sweep sweeps back to the swept angle, and prints that
it did. Apps still see the hinge go to DeviceHub's angle and back, about a second
in all: rotated at a swept 60 degrees with DeviceHub open, an app gets the inner
display open flat, then the outer display again. With DeviceHub's pose on the
same display as the swept angle (`pose closed`, then `hinge 60`), the outer
display stays live throughout: below 85 degrees the sweep back uses the `--fade`
profile, which hands the display off near 85. A `pose` or a `hinge replay` clears
the remembered angle.

`state` prints what an app has, read from SpringBoard's log of the device pose it
uses, next to DeviceHub's own angle and each display's screenshot:

```
hinge: 60.0° closed, device landscape left, outer display landscape right (SpringBoard, 4 s ago)
DeviceHub's hinge: 0.0° (pose and rotate move the hinge here)
last sweep: 60° (rotate sweeps back to it)
outer display: live, landscape (2034x1398)
inner display: black, landscape (2853x2007)
rotations recorded: 0 (quarter turns right, for touches)
```

SpringBoard logs a pose after each fold, sweep and rotation, so the line is the
latest one, with its age. Status is what SpringBoard reports: at a swept 60 degrees
it says `closed`, as `UIHinge.status` does. `state` takes about 8 seconds.

`hinge` needs only a booted simulator, not DeviceHub's window or Accessibility
access. The first time, it builds a small helper for the simulator and caches it
in `~/Library/Caches/devicehubctl`. It runs the helper inside the simulator with
`simctl spawn`, and the helper talks to a private SpringBoard service. Nothing is
injected and SpringBoard isn't changed.

### Touches

`tap` presses an element through accessibility, which isn't a finger. `longpress`,
`split`, `touch` and `drag` send real touches to the simulator's digitizer service,
the way idb does, except they also reach the Duo's inner display.

A `touch` with several points sends them over one connection, 0.3 s apart, so
they all land inside a window an app gives, a menu that fades after a few seconds
or a double tap. Separate `touch` runs take 3 to 4 s each.

`touch` and `drag` take points as fractions, 0 to 1, of the screenshot
`xcrun simctl io <udid> screenshot --display=N` saves, from its top left corner,
as saved: the Duo's inner display counts in its landscape screenshot, and a
device turned with `rotate` in its turned one. These two need only a booted
simulator, not DeviceHub or Accessibility access.

`rotate` records each turn per simulator, and touches follow it, as do
`press "Rotate Left"` and `press "Rotate Right"`. On a device with only a Rotate
Left control (the iPhone SE 3rd generation), `rotate` presses it three times per
turn. If the app
didn't turn with the device (its screenshot keeps its shape), touches follow the
app instead. A rotation made by hand in DeviceHub isn't recorded; rotate back
upright by hand, or keep rotating with `devicehubctl`.

`longpress` and `split` find an element's place from the screen tree. DeviceHub
reports that tree at the inner display's portrait size whichever display is
live, so `devicehubctl` scales it to the live display's screenshot. Apps are
read the way their screenshot shows them, and the Home Screen in the display's
native frame.

On a Duo, touches go to whichever display is live, found by screenshotting both
and taking the one that isn't black. `--display outer` or `--display inner`
picks one instead.

dtuhidd's digitizer message carries two points, which is what `pinch` and
`twofinger` use. `fingers` goes another way for any number. A second helper
runs inside the simulator, builds the touch as one HID event per finger under a
hand event, and dispatches it as the display's own touchscreen: the
`CoreDevice touchscreen(<id>)` service dtuhidd keeps for each display, found by
the display's unique ID. backboardd then routes and maps it just as it does
dtuhidd's touches, and points use the same frame, so `fingers` takes the same
fractions and follows rotations the same way. It's built and cached like the
hinge helper, on first use.

Drags are a straight line at about 60 moves a second. They scroll lists and move
the Split View divider. They don't turn Home Screen pages; `split` turns pages
through accessibility instead.

### Split View on the iPhone Duo

```sh
devicehubctl <udid> pose open
devicehubctl <udid> press Home
devicehubctl <udid> split Settings dev.individuation.chiptune
```

`split` finds the icon on the Home Screen's pages, holds it for 1 second and
chooses Open in Split View. The icon's menu opens only for a hold of about 0.7
to 1.5 seconds; from about 2 seconds the Home Screen goes into jiggle mode
instead. If no menu comes, it presses Home and tries once more. The icon's app
takes the left half, and the bundle id you pass is launched into the right. If
the menu has no Open in Split View, it says what the menu offered.

The divider sits at x 0.5 of the inner display's screenshot. Released between
about 0.24 and 0.76 it settles back at half; at 0.18 or less, or 0.8 or more,
Split View closes.

## Limits

- **Typing goes through the on-screen keyboard.** `type` presses its keys one at
  a time, about one a second, switching to Shift and the number or symbol
  layouts as it needs to. iOS autocorrect still applies, so check the field with
  `tree` afterwards. Keys that aren't on the on-screen keyboard (arrows, Escape,
  Command shortcuts) can't be sent, and setting a field's value through
  accessibility shows the text without the app receiving it.
- **Navigation bar buttons aren't in `tree`.** Edit, Done, Close and Cancel in
  a sheet's or popover's bar never reach DeviceHub's accessibility tree. Touch
  them at their place in a screenshot.
- **`twofinger` moves in straight lines.** For a rotation that follows the
  circle, use `fingers 2 rotate`; for curves, `fingers path` or `fingers script`.
- **The fingers of one `fingers` run go down and lift together.** A gesture
  where one finger lands after another needs separate runs.
- **`fingers` is checked on iOS 27.1.** It relies on dtuhidd's touchscreen
  services being named after the display they belong to (`LCD`, and `LCD-1` for
  the Duo's inner display). If a runtime names them differently, it stops with
  "No touchscreen for display" rather than touching the wrong screen.
- **Rotation is checked on some turns.** Touches were checked on the outer
  display at 0, 1 and 3 turns and on the inner display at 0 and 1. Upside down
  hasn't been checked.
- **No Home Screen swipes.** A drag across the Home Screen doesn't turn the
  page. `split` uses the page dots' accessibility actions instead.
- **No coordinates in `tree`.** It lists elements by label and identifier only.
  Take coordinates for `touch` from a screenshot.
- **The hinge depends on a private service.** `hinge` is tested on the iOS 27.1
  runtime only, and a new Xcode could break it.
- **Button labels can change.** It presses DeviceHub's buttons by their labels
  (Closed, Partially Open, Open, Rotate Right). If an Xcode update renames them,
  `controls` shows the new names.

## Agent skill

`skills/devicehubctl/SKILL.md` teaches a coding agent (Claude Code, Codex and
others) when and how to use the tool:

```sh
npx skills add ChrisThoma/devicehubctl
```

## License

MIT
