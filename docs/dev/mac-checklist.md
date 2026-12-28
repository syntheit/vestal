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
- [ ] Play and pause: with Spotify or Music playing and the `media` widget shown, press play/pause three times: it pauses, plays, pauses. Next skips one track, also the second time. Then quit the player, start it again and press play/pause: it still works.
- [ ] Volume: with a display's HDMI or DisplayPort sound as the output, the media bar shows no percentage, not 0%. Back on the speakers it does, and a click on it mutes and unmutes.
- [ ] Temperature: `vestal fetch system --local` on an M3 or M5 gives `temperature.cpu` a plausible value.
- [ ] Uptime: on a Mac that has slept since it started, `vestal status` and `uptime` agree.
- [ ] Solid background: `"theme": {"background": "none", "colors": {"bg": "#203040"}}` colors the whole window blue-gray at once, and the dashboard fades in over it. While it is shown, edit `bg`, then set `aurora`, `blur`, `mesh` and `none` again: each edit changes only the background, with no flash, and the texts look the same over the blur as in 0.5.0.
- [ ] Aurora and reload: with `aurora`, edit a widget while the dashboard is shown: the aurora moves on without starting over. The first opening after a start is not slower than in 0.5.0.
- [ ] Display sleep: open the dashboard, `pmset displaysleepnow`, wait a minute and wake the display: the dashboard is still there, a popup too if one was open, and `vestal sources` (run over SSH, or right after) shows that `system` was not fetched meanwhile and is again now.
- [ ] Pinch, with `"gesture": "pinch"`: it opens and closes the dashboard 15 seconds after the Mac woke from sleep, and with a Bluetooth trackpad connected after vestal started (a few seconds later). On a Mac without a trackpad `vestal status` warns until one connects. The dashboard follows the fingers without jumping, also after several wakes.
- [ ] Traffic: with more than 4 GB received since the start, `vestal fetch system` during a large download gives `network.rx` its real rate, and `network.today` grows with it.
- [ ] Any player: with `{ "version": 1 }` and Spotify closed, play something in Music. macOS asks once whether Vestal may control Music; then the media row shows the track. With Spotify playing too, the row shows Spotify. With neither running, no question comes and there is no row.
- [ ] Popup card: with the default palette, open a host's popup from `systemHealth`: the card is `#1a1c26` with a faint light edge and a shadow. With `"theme": {"colors": {"bg": "#f5f5f5", "text": "#111111", "subtle": "#111111a6", "dim": "#11111176"}}` it is a light card with dark text.
- [ ] Text: `dim` and `subtle` texts read well over the blur and the aurora, and dividers are as faint as in 0.5.0.
- [ ] Keyboard: on the default dashboard press `?`: a card lists the keys, sharp and not cut off; `?` closes it. Hold down: a light accent background moves from row to row to the last. Enter opens that row, and holding enter opens it once.
- [ ] Reduce Motion: show the default dashboard: the aurora moves slowly, as in 0.5.0, and is as sharp. Turn Reduce Motion on in System Settings while it is shown: it stands still. Hide and show: still the same picture. Turn it off: it moves again without hiding. The same with `"background": "stars"`.
