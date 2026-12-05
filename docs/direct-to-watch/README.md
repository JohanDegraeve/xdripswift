# Direct to Watch migration

## Commit diagrams

The diagrams follow the review series from stock xDrip4iOS 7.3.0 (`72aa309`) to the completed prototype. Each frame keeps the full reading path in view and expands the boundary changed by that commit. In the stock frame, the layer colors identify responsibilities inside the existing owners.

Green arrows highlight live wiring changed by the commit. Gray arrows show existing live wiring. Amber traces the existing iPhone Activity Log branch when the glucose processor creates a new `BgReading`. Dashed orange arrows show the Watch build dependency in the Libre 2 compilation frame.

| Revision | Diagram | What changes |
| --- | --- | --- |
| `72aa309` | [Stock Dexcom Direct to Watch](commit-diagrams/00-72aa309-stock.png) | The archive, sync, and output paths carry Dexcom-shaped reading rows. The phone matches saved readings within 150 seconds. |
| `616eb2e` | [Shared reading cutover](commit-diagrams/01-616eb2e-shared-readings.png) | The Watch archives and sends `DirectWatchBgReading`. Import and display use each row’s overlap window. |
| `393e866` | [Messages and dual-link controls](commit-diagrams/02-393e866-messages-dual-link.png) | Blue dispatches setup, control, and acknowledgement in order. Both live Dexcom pages call the shared Purple controls. |
| `0cc8b5c` | [Dexcom sensor adapters](commit-diagrams/03-0cc8b5c-dexcom-adapters.png) | Teal owns Dexcom setup, Watch radio, and iPhone admission. The shared reading path continues downstream. |
| `b667004` | [Libre 2 Watch compilation](commit-diagrams/04-b667004-libre2-build.png) | The Watch target compiles stock Libre 2 Bluetooth. Libre 2 collection stays on the iPhone. |
| `29cd902` | [Libre 2 Watch Standby](commit-diagrams/05-29cd902-libre2-standby.png) | The Watch saves or removes Standby and returns the matching receipt. The iPhone retains collection. |
| `205ca2f` | [Libre 2 Handoff, Return, and readings](commit-diagrams/06-205ca2f-libre2-handoff.png) | Manual Handoff and Return move the link. Watch samples reach Green and Gray. Stock NFC recovery triggers revocation. Offline Watch restart uses the saved grant. |
| `12881e9` | [Watch-owned Nightscout through Return](commit-diagrams/07-12881e9-nightscout-return.png) | The Watch can finish delivering readings it owns after the iPhone resumes collection. |
| `a5e5262` | [Bluetooth wake and Reset](commit-diagrams/08-a5e5262-libre2-wake-reset.png) | Bluetooth wake reaches the active Libre 2 radio. Manual Reset replaces the transmitter and scans without the saved peripheral UUID. |
| `ad0ccf1` | [Watch Location and Sync Test](commit-diagrams/09-ad0ccf1-watch-diagnostics.png) | Both policies expose manual tests scoped to the current connection or grant. |
| `6585395` | [Bluetooth status on both devices](commit-diagrams/10-6585395-libre2-status.png) | The Watch reports the Libre 2 phase and timer origin. Both pages render the phase and elapsed time. |

The final documentation commit follows `6585395`, the last commit with application changes.

## Page renders

These source-based renders show the prototype at `e126770` with example device and service states. The iPhone starts the location and notification tests for either policy, and the Watch runs them.

- [iPhone setup](page-renders/iphone-setup.png) shows Dexcom collection, Libre 2 Standby, and Libre 2 collecting on the Watch.
- [Watch collection](page-renders/watch-collection.png) compares the full scrollable pages during active collection.
- [iPhone Testing and Logs](page-renders/iphone-testing-and-logs.png) shows the default-off location setting, the manual notification test, and log controls for both policies.
