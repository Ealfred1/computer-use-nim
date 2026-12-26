# Plan: the agent's own cursor, and drawing on screen

Briefed 26 December 2026, from Skydive's on-screen cursor. macOS first. No voice. Nothing here is built yet.

## What you will see

- A second, clearly different pointer for the agent, with a short label such as "Claude". It glides to
  where the agent is about to act and pulses when it clicks.
- Circles, arrows, boxes and short labels the agent draws to show you something.
- Both disappear when you stop the agent, and after a few idle seconds.

## One honest limit

macOS has one real pointer. Phase 1 draws the agent's pointer, but a click still moves yours to the same
place. Leaving yours where it is means sending clicks straight to one app, which some apps ignore. That is
phase 3, an experiment that may fail.

## How it works

| Part | Choice |
|---|---|
| Who draws | The menu bar app: one transparent window per screen that lets every click through |
| How the server asks | One line of JSON per event on a private pipe from the server to the app. No new network port |
| Without the app | The server works as now and says drawing needs the app |
| Screenshots | The app is left out of captures, so the agent does not see or click its own drawings |
| New tool | `draw_on_screen`: shapes in screenshot coordinates, a time limit, and clear |
| Look | Flat shapes with a thin outline, no shadows, labels in sentence case |

## Safety rules

Anything that can draw on the screen can also mislead the person looking at it.

- Outlines only, no filled areas, so nothing can be covered or faked.
- Labels are short. Every drawing fades after 10 seconds at most.
- Everything is hidden while a system dialog or our approval code is showing.
- The stop keys and mouse shake clear the screen, and nothing is drawn while stopped.

## Phases

| ID | Goal | Done when |
|---|---|---|
| 0 | Sign the app with a real certificate | A rebuild keeps the three macOS permissions |
| 1 | Agent pointer that follows its actions | Visible on both screens, absent from screenshots, clicks pass through |
| 2 | `draw_on_screen` | Each shape lands on the right pixel on Retina and second screens; the safety rules are tested |
| 3 | Experiment: click without moving your pointer | A list of which everyday apps accept it |
| 4 | Linux | GNOME extension draws it; X11 uses an overlay window |

Phase 0 comes first: without it, every rebuild during this work asks you for the permissions again. It uses
a code signing certificate from your keychain, which macOS may ask you to approve.
