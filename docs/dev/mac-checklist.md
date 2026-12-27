# To look at on a Mac

CI compiles the macOS app, runs its tests and compares pictures with the base of each pull request. What is listed here needs a person at a Mac. Remove a line once someone has looked.

- [ ] A wide moon: `vestal gallery --only moon-wide flip-wide sunMoon --out /tmp/gallery`. The disc is in the middle of its box, lit on the right; the flip tiles are in the middle too; the sun is on its arc.
- [ ] Links: with the browser closed, click a link on the dashboard. It opens, and no error shows, also after 10 seconds.
- [ ] Starting from the command line: `vestal quit`, then `vestal toggle focus` (a view that isn't the default one), from `Vestal.app` and from a bare build. The dashboard opens on that view, in front and with the keyboard.
- [ ] Starting at login: turn Vestal's login item on, log out and in. The dashboard stays hidden, `vestal status` answers, the hotkey and the pinch open it, and `vestal quit` ends it.
- [ ] Sleep: give a source `"when": "always"` and `"refresh": "20m"`, wait for a fetch, and let the Mac sleep for half an hour. Within seconds of waking, before the dashboard is shown, `vestal sources` gives it an age of a few seconds.
- [ ] Time zone: with vestal running and hidden, change the zone in System Settings and show the dashboard. The digital clock and an `analog` one both have the new time.
- [ ] Held keys: with `"keys": { "o": { "run": ["say", "one"] }, "p": { "run": ["say", "two"], "repeat": true } }` hold `o`, then `p`. The first speaks once, the second over and over. Holding tab still moves through the pages.
- [ ] Pictures: an `image` widget with a phone photo taken upright, once as `cover` and once as `contain`, 300 wide and 120 high. It stands upright, sharp and undistorted, and `cover` stays inside its box.
- [ ] Calendar changes: with `agenda` on the dashboard, no `ics`, `caldav` or `thunderbird`, and vestal just restarted, add an event for today in Calendar.app. It shows within about 5 seconds, also when it was added while the dashboard was hidden. Do it once more with calendar access reset (`tccutil reset Calendar`, restart vestal, allow it when asked, only one prompt).
- [ ] No loop: with nobody touching the calendars, the age of `calendar` in `vestal sources` grows past a minute.
- [ ] Player changes: with a Spotify or Music widget shown, pause and skip in the player: the widget changes at once. Hide the dashboard, skip a track, show it: the new track is there. `vestal sources` gives a `media` source that nothing reads no new age.
