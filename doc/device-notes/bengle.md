# Bengle Device Notes

## External auxiliary scale

BengleVirtualScale remains the primary ScaleController scale. When Bengle is
connected, automatic external primary-scale discovery is skipped as before.
An explicit auxiliary request may still select an externally discovered scale;
the request uses the generic device connection operation with
connectionRole=auxiliary. The auxiliary registry owns that session and its
snapshot/tare stream, while shot sequencing and stop-at-weight continue to read
only the integrated primary scale.

Domain knowledge for the Bengle machine implementation
(`lib/src/models/device/impl/bengle/`,
`lib/src/models/device/impl/de1/unified_de1/*_capability.dart`,
`lib/src/models/device/{bengle_interface,scale_calibration,cup_warmer}.dart`,
`lib/src/models/firmware_wake_window.dart`,
`lib/src/controllers/presence_controller.dart` Bengle sync,
`lib/src/services/webserver/de1handler.dart` Bengle endpoints).

## Settings MMR coalescing

Bengle settings use the individually validated fan/tank, flush, and heater groups
across transports; steam-purge/USB stays sequential. Build 472 is the measured
reference, not a runtime version check. Revalidate grouped reads against
individual values when the device protocol changes: incorrect settings can
look like a successful response.
BLE was not separately physically measured, and no BLE hardware run is claimed.
The model-level `purgeUsb` parameter exists for protocol testing; the handler
ignores that selector token and cannot enable the failed pair. Measurements and
the accepted selector names are recorded in
[settings coalescing validation](bengle-settings-coalescing.md).

## Supported firmware surface

Use `GET /api/v1/machine/capabilities` to decide which controls to show.
Bengle provides `cupWarmer`, `integratedScale`, `stopAtWeight`, `ledStrip`,
`scaleCalibration`, `preheat` and `wakeSchedule`. Additional capabilities such
as [piston purge](#piston-purge-and-recovery) depend on the current connection.
Plain DE1 returns an empty list. Unsupported Bengle endpoints return 404.

For the protocol addresses, types and units used by Decaid, see
[`BengleMmr`](../../lib/src/models/device/impl/bengle/bengle_mmr.dart).

| Row | Register | Address | Kind | Notes |
|-----|----------|---------|------|-------|
| 39 | ScaleCalCmd | 0x00803880 | int32 0..5 | calibration command |
| 40 | ScaleCalState | 0x00803884 | int32 | packed state u32 |
| 41 | ScaleCalWeight | 0x00803888 | float | 0.1 g units |
| 45 | FrontLEDAwake | 0x00803898 | int32 | 0x00RRGGBB, persisted |
| 46 | RearLEDAwake | 0x0080389C | int32 | persisted |
| 47 | FrontLEDSleep | 0x008038A0 | int32 | persisted |
| 48 | RearLEDSleep | 0x008038A4 | int32 | persisted |
| 50 | CupWarmerMode | 0x008038AC | int32 0..1 | RAM-only, boots to 0 |
| 54 | InactivitySleepTimeout | 0x008038BC | int32 0..240 | persisted, minutes |
| 55 | SetLocalTimeOfWeek | 0x008038C0 | int32 0..604800 | RAM-only clock |
| 56 | ScheduleEntry | 0x008038C4 | int32 | packed window, RAM-only |
| 57 | ScheduleControl | 0x008038C8 | int32 0..255 | 0 clear+disable, 1 enable |
| 58 | MatCurrentTemp | 0x008038CC | float | deg C x 10; 0 = no valid reading |
| 59 | MatPreheatEnable | 0x008038D0 | int32 0..1 | persisted |
| 60 | MatPreheatLeadMin | 0x008038D4 | int32 0..120 | persisted |
| 61 | MatPreheatActive | 0x008038D8 | int32 0..1 | read-only |
| 63 | FeatureCaps | 0x00803970 | int32 bits | read-only; bit 0 = DE1 emulation, bit 1 = Piston Purge; Decaid reads bit 1 in the Piston Purge negotiation at connect; not on the firmware master branch |
| 67 | PumpPurgeStatus | 0x00803994 | int32 word | read-only, RAM only; flag, cause, stage + 1, last result; not on the firmware master branch |

## DE1 emulation (removed)

- Decaid does not send the DE1 emulation switch. It always writes 0 to
  `T_ShotTail.Unused[0]` (tail frame byte 3; byte 0 is the frame number).
  The tail frame keeps its size and offsets, because it also carries
  MaxTotalVolume.
- On a firmware image with DE1 emulation, 0 means off (native). On an image
  without it, the firmware does not read the byte. So 0 is safe on every
  image.
- Decaid writes the Step Shaper block of a profile on every Bengle
  upload. Decaid ignores FeatureCaps bit 0.
- The Step Shaper report can still give source 3 (`inactive`) from old
  firmware. Old shots keep `de1Emulation` as recorded.

## Piston Purge registers (rows 29, 63, 67; state 0x17)

- Rows 63 and 67 and state 0x17 are on a firmware lane image, not on the
  firmware master branch. Their numbers can change before the lane merges.
- The substate in state 0x17 is the purge stage + 1 (1-14). Decaid decodes
  it by the state, because the same numbers mean other substates elsewhere.
  The walks run M1, M2, M2, M1, so the order is not monotonic.
- Idle substate 26 is PumpPurgeNeeded.
- Client behaviour: see [Piston purge and recovery](#piston-purge-and-recovery).

## Scale calibration

- With the platform removed, place a known mass directly on either load cell
  and run `latch`. Repeat on the other cell. Order does not matter; calibration
  is saved after both cells have been detected.
- A calibration command can be refused while another step or a shot is
  in progress. Check for a change of step before continuing. `abort`
  returns to idle. For a simple tare, use the integrated scale instead.
- `weightGrams` is required for latch. Decaid clamps it to 1..10000 g and
  preserves fractional grams.

### Scale calibration protocol (rows 39-41)

- Engine is order-free: platform removed, a known mass placed directly on
  either load cell, `latch` run once per cell; the firmware auto-detects the
  loaded cell and the second distinct-cell latch solves and persists the
  calibration.
- Commands are staged asynchronously: the firmware starts a step on its
  next main-loop pass, so a read just after the write can still show the
  old step. A non-zero command is ignored, with no error, while the cal
  machine is busy, during a shot, or outside the shot machine's idle wait
  state (which reports the API state Idle). Acceptance is therefore
  observed: after the write the host re-reads ScaleCalState every 100 ms
  for up to 1.5 s and accepts when the step leaves its previous value
  (abort: when the step reads Idle). The command is never written twice.
- Zero and latch are refused before any write unless the latest
  machine state is `idle` (REST 409 `notReady`). A command written but
  not taken is REST 409 `notStarted`.
- ScaleCalState packing: step bits 31-24, cell bits 23-20 (0 none, 1 A,
  2 B), sub-state bits 19-16, seconds remaining bits 15-8, status bits 7-0
  (0xFF = none/in-progress; mirrors C_LoadCellCal::E_CalStatus).
- Wire value 3 was the old explicit point-2 step, never emitted by current
  firmware; unknown values decode as idle. Commands 4/5 (explicit
  left/right latches) are retired.
- Quick tare (3) is deliberately not exposed: Decaid already has the
  integrated-scale tare path (ScaleTare 0x0080388C).
- weightGrams is required for latch, clamped 1..10000 g; the firmware
  stores it as a float, so fractional grams are preserved.
- Client submissions are serialized so concurrent submissions cannot
  interleave their acceptance reads.

## LED palette

- Saving the palette changes the colours for the current phase immediately.
  The other colours appear on the next sleep or wake transition.
- `frontSwitch` follows the front strip and cannot be set independently.
  Black selects the switch defaults (awake `0xFFF0C8`, asleep `0x555043`).
- `previewLedStrip` changes the displayed colours without saving the palette.
  It can show a sleep colour while the machine is awake.
- `setLedStrip` always saves the entire palette. A different client may
  have changed it since Decaid last read it. Preview skips repeated colours
  until sleep, wake, reconnect or a save, including a partially failed save.
- Colours have 8-bit precision per channel. Decaid keeps the high byte of
  each 16-bit channel (`& 0xFF00`) and derives the switch colour from that
  result. A front colour with only low bytes set therefore uses the defaults.
  The real device and simulators share `LedStripState.canonical()` in
  `lib/src/models/device/led_strip.dart`.
- Decaid reads the palette on connection. A failed read or partial save
  leaves the palette unknown, not black. Commit is a compatibility no-op.
  Reset reloads the saved palette rather than undoing a save, and returns
  null on failure even when an older cached value exists.

### Preview restoration

On current machines the displayed colours revert to the saved palette on
boot, sleep or wake. Older firmware may persist changes to the live colours;
avoid continuous preview updates on those machines. Always clear preview
when leaving the picker rather than waiting for a phase change.

Clear reloads the saved palette and restores both strips for the current
phase. If the machine wakes or sleeps during restoration, Decaid tries again.
After five attempts it reports failure rather than blocking other writes.

## Cup warmer

- Manual heating requires an idle machine, manual mode enabled and a
  positive setpoint. It starts disabled after every power cycle. Decaid
  never re-enables it on reconnect.
- A missing temperature reading is reported as null, not zero.
- Backwards-compatible PUT contract: a temperature-only cupWarmer request
  also enables manual heating (the original endpoint behavior); an explicit
  `enabled` field never passes through an intermediate enable write
  (explicit false disables without destroying the persisted setpoint, which
  scheduled pre-warm needs).
- Scheduled preheat starts `leadMinutes` before a wake window and ends
  when it closes. It does not wake the machine. It requires a valid clock,
  an enabled schedule and a positive setpoint. The machine retains the
  preheat settings. `active` refers only to scheduled heating, not manual
  mode. Decaid sets the lead time before enabling preheat. When disabling
  preheat, it turns heating off before updating the lead time.

## Wake schedule + presence sync

- The tablet controls sleep while connected. For unattended sleep, Decaid
  sends `sleepTimeoutMinutes` on connect and on changes. Zero disables it.
- Decaid sends local time in seconds since Sunday at midnight, using calendar
  fields to avoid a daylight-saving offset. It refreshes the clock and schedule
  at each connection. A time zone or daylight-saving change during a long
  session takes effect on the next settings change or reconnect. Until then,
  unattended wake and preheat times can be offset.
- Windows use local minutes, inclusive start (0..1439) and exclusive
  end (1..1440). Split overnight windows at midnight. The machine accepts
  up to 32 entries.
- Decaid disables the previous schedule before updating the clock, then
  sends the new windows and enables the schedule if it has entries.
  Resending a schedule should not wake a machine put to sleep manually
  in the same window.
- Translation rules (app WakeSchedule -> firmware windows):
  - disabled schedules are dropped;
  - `keepAwakeFor=N` -> window [start, start+N);
  - no `keepAwakeFor` -> [start, start+240) (the longest unattended awake
    stretch the firmware can represent; product decision 2026-02-14);
  - an empty `daysOfWeek` means every day (matches WakeSchedule.matchesTime);
  - Dart weekday (Mon=1..Sun=7) -> firmware dow (`weekday % 7`);
  - windows crossing midnight split into [start, 1440) on day D and
    [0, end) on day D+1; durations beyond a day keep splitting;
  - result truncated to 32 entries.
- Presence sync (`presence_controller.dart`): pushes are serialized and
  coalescing — every trigger bumps a generation, a single drain applies the
  newest desired state, and the pushed cache commits only after a complete
  successful transaction. A failed push is retried automatically up to 3
  attempts with 2 s backoff, and each desired generation receives its own
  retry budget (the attempt counter resets when the generation changes); a
  newer generation arriving during the backoff supersedes the failed
  attempt (the stale state is never pushed on its own); after the bound
  the state stays dirty until the next trigger (settings change or
  reconnect). A mid-flight machine replacement must not
  mark the new machine synchronized, so the cache commits only when the
  device is still the one pushed to.
- Master toggle (userPresenceEnabled): when off, firmware must not own any
  timeout or wake table, so it receives timeout 0 and a cleared, disabled
  table (the wake table runs without the tablet).

## Integrated scale

When Bengle is connected, `BengleVirtualScale` is attached automatically and
automatic external primary-scale selection is skipped. Explicit discovery and
connection of external auxiliary scales remain supported; see
[scale connection ownership](../DeviceManagement.md#scale-connection-ownership).
The virtual scale appears in REST and
WebSocket inventory, but connect and disconnect commands reject its ID because
its lifecycle follows the machine.

Machine telemetry supplies signed weight and flow to `BengleVirtualScale`
and temperature to the milk-probe sensor. The machine supports tare,
stop-at-weight and stop-at-temperature.

`GET /api/v1/machine/capabilities` includes `integratedScale` for Bengle and is
empty for plain DE1 machines.

## Piston purge and recovery

A Bengle may require a piston purge after transport or service before it will
make drinks, rinse or clean. The same action is available for voluntary
maintenance. It is separate from steam purge and `airPurge`.

### What a client should do

1. **Check support on each connection.** Look for `pistonPurge` in
   `GET /api/v1/machine/capabilities`. If absent, hide the action. Do not
   infer support from the model, build number or a previous connection.
2. **Check whether recovery is required.** Read `pumpPurgeRequired` on
   `GET /api/v1/machine/state` or `/ws/v1/machine/snapshot`. This is a
   top-level snapshot field, not part of `/api/v1/machine/info`. Plugin
   `stateUpdate` events omit it when unknown.
3. **Offer Start only while idle.** If required, explain why drinks and
   cleaning are unavailable. If confirmed clear, offer optional maintenance.
   Only on explicit user action, send `PUT /api/v1/machine/state/pistonPurge`.
   A 200 means the request was sent, not that the machine started or finished.
4. **Follow progress.** If the state is already `pistonPurge`, show the
   current substate and offer Stop (`PUT /api/v1/machine/state/idle`).
   Stages may repeat. Do not start a second run or display a percentage.
5. **Confirm clearance.** Read `GET /api/v1/machine/pistonPurge` on connection
   or reconnection, when prompted by `pumpPurgeNeeded`, or on return to idle.
   Neither idle nor `purgeDone` proves recovery. The requirement can remain
   while the machine parks. Recheck status before dismissing the prompt.

| Snapshot value | Meaning |
| --- | --- |
| `true` | Recovery required, even if another idle substate hides the prompt. |
| `false` | The machine confirmed that no purge is required. |
| `null` or absent | Unsupported or unknown. Do not treat this as clearance. |

### Status and failures

The status endpoint is read-only. Use `required` for the current requirement.
To report whether a particular attempt succeeded, observe that run and check
its outcome: a refused start can leave the previous result unchanged.

| Field | Meaning |
| --- | --- |
| `required` | Boolean. Only a fresh `false` clears an existing recovery prompt. |
| `cause` | Last reason: 0 none, 1 transport, 4 service, 5 read failure. |
| `stage` | 0 inactive; otherwise the current stage, starting at 1. |
| `lastResult` | 0 none/reset, 1 done, 2 time limit, 3 stopped, 4 interrupted, 5 setup needed, 6 not ready, 7 old firmware, 8 step failed, 9 overpressure, 10 outlet blocked, 11 sensor fault, 12 low water, 13 pump fault. |

Treat unrecognized codes and `purgeUnknown` as unknown, not success. Use the
status endpoint rather than raw reads: Decaid rejects raw requests that
interfere with its status reads.

A 404 means unsupported, 409 means the start conflicted with the current
operation or was cancelled, and 503 means the machine is busy or its queue
is full. A 500 or 504 means the request could not be confirmed. Status may
remain unavailable until a late response arrives or the machine reconnects.

Stopping or disconnecting cancels a queued start. Disconnect is **not** a
stop command for a run already sent. Decaid never starts or resumes a purge
automatically. After a timeout, stop or disconnect, check state and status
before offering another explicit start. Never replay a refused drink.

### Simulate a required purge

Use `--dart-define=simulate=bengle --dart-define=simulatePistonPurge=true`.
The simulated Bengle starts with recovery required. A completed run keeps
the requirement through `purgeDone`, then clears it. Stop leaves the prior
requirement unchanged; reconnecting does not restart the run. Without the
second flag the simulator does not advertise this capability. Simulation
checks the client workflow, not physical motion or parking.

## Guided descale

A Bengle that knows the guided descale runs the whole job itself: cooldown,
acid passes, rinse and the final check. A client shows the open prompt and
sends the answer of the user. The machine owns every limit, lock and time. A
client never decides that the machine can heat.

Decaid reads bit 0x4 of `FeatureCaps` at each connection. A failed read
counts as no support. With support it writes bit 0x8 with the other app flags,
and `GET /api/v1/machine/capabilities` lists `guidedDescale`. Without support
the routes return 404 and `descaling` works as on a DE1.

### What a client should do

1. **Check support on each connection.** Look for `guidedDescale` in the
   capabilities. If absent, do not show the guided descale.
2. **Start only on explicit user action.** Send
   `POST /api/v1/machine/descale/start` with `{"phase":"cooldown"}`. A 202 means
   that the request was sent. A refusal shows as `errorTooHotForDescale` in
   `idle`, and `cause` in the status gives the reason.
3. **Follow the status.** Read `GET /api/v1/machine/descale` about once a
   second. Show the text for `prompt` and answer with
   `POST /api/v1/machine/descale/command` and the current `promptNumber`. Read
   the status again: a changed prompt, step or cause is the only confirmation.
   Permit the answer to a tank prompt as `tankCheck` says (see
   [Tank and water level](#tank-and-water-level)).
4. **Start the acid phase.** When the cooldown ends, the state is `idle` with
   `descalePending`. Send phase `acid` within 2 h, or the session ends. The
   machine changes to `waterPathRinse` by itself. Phase `rinse` is only for a
   machine with `acidFlag` true that waits in `idle`, `needsWater` or `busy`.
5. **Stop with `PUT /api/v1/machine/state/idle`.** After the acid prompt a stop
   goes to the rinse, not to normal use.
6. **Read the record** when `step` is 0 and `acidFlag` is false. The machine
   can still replace the record before that.
7. **After a lost connection**, read the status, send action 8 and continue at
   the open prompt with its new number.

### Program and flow test

The machine has one program: an acid pass of 20 min that can repeat. Prompt 3
offers one more pass and can come after each pass. `flowFirst` is a reading in
the acid after the first pass, so it is null before that pass ends. In the
record, `restrictionBefore` is the same reading and `restrictionAfter` is the
check in plain water after the rinse. `message` 2 means that the flow is
normal.

### Tank and water level

While prompt 2, 4, 5 or 8 is open, `tankCheck` shows what the tank needs.
Prompt 8 (the tank is out or low) waits for action 1.

| `tankCheck` | The machine | Answer |
| --- | --- | --- |
| null | The firmware does not report it. | On |
| 1 | The tank is ready. | On |
| 2 | Waits for the tank to go out. Never at prompt 8. | Off |
| 3 | The tank is out. | Off |
| 4 | The tank is in, with no good level yet. This can take 15 s. | Off |
| 5 | The level is below the refill mark. | Off |
| 6 | Ready, but with less water than one rinse needs. Only at prompt 4. | On; ask the user to fill the tank. |

- **A refused answer counts nothing.** The prompt and its number stay, and
  `cause` is 4 (no tank) or 5 (low level).
- **One tank change is enough** for each prompt.
- **Give a way out for a broken tank sensor.** At prompts 4 and 5 with
  `tankCheck` 2 to 5, ask the user if the tank is in, then send action 9. It
  opens prompt 6 and counts no failed rinse. At prompts 2 and 8 the user can
  stop.
- **Prompt 6 can also open after an answer** at prompt 4 or 5, when the tank is
  ready but the machine cannot go on. `cause` gives the reason, and no failed
  rinse is counted.
- **Action 1 at prompt 6** opens prompt 5 if prompt 6 came from prompt 5, else
  prompt 4. It does not ask for a tank change again.
- **Two failed rinses block action 1 at prompt 6.** Only a rinse that started
  and stopped is a failed rinse. After two, the machine ignores action 1: the
  prompt and its number stay, until action 7 permits one more rinse or the
  machine restarts.
- **After prompt 8 the rinse goes on at the same point.** At prompt 4 ask the
  user for at least 1.5 L.

Firmware that gives null at these prompts works differently:

- It does not know action 9. Do not turn the answer off: it counts a refused
  answer at prompts 4 and 5, and the third one opens prompt 6 and
  is a failed rinse too.
- Action 1 at prompt 6 opens prompt 4 and needs a new tank change. The limit of
  two failed rinses is the same.
- With less than 1.5 L it can refuse the answer at prompt 4, and at prompt 8 in
  the rinse, with `cause` 5 above the refill mark. It does this at most two
  times for each prompt and does not count these two answers.
- After prompt 8 the rinse can start again from its beginning. Tell the user to
  empty the jug and the drip tray too.

### Planned pauses

In some steps the machine waits with the pump off, for example to soak parts
in the rinse. Show this, or the user thinks that the machine stopped.

| `plannedPause` | `plannedPauseSeconds` | Meaning |
| --- | --- | --- |
| false | null | No planned pause. |
| true | 5 to 1270 | Time left, rounded up to a multiple of 5 s. |
| true | null | The end is not known. |

Count down between two reads and correct the time at each read. Both fields
show no pause while a prompt is open. False alone does not mean that the pump
runs: after the cooldown the machine waits in `idle` for phase `acid`.
Firmware before the planned pause always gives false.

### What Decaid does

- `PUT /api/v1/machine/state/` with `descaling`, `cooldown` or
  `waterPathRinse` returns 409 on a machine with support. The old request
  starts no guided session.
- The machine clears bit 0x8 when the owner of the connection changes. Decaid
  writes the flags again before each start, and sends no start when that write
  fails. A descale state with substate 0 shows that the bit is lost, so Decaid
  writes the flags one time for each such change.
- A state request in a session is a stop. Before the sleep timeout or the wake
  schedule requests a state, Decaid reads the status. It sends the request
  only when `step` is 0 and `acidFlag` is false. A failed read sends nothing
  and Decaid tries again later.

### Simulate a guided descale

Use `--dart-define=simulate=bengle`. The simulated Bengle always advertises
`guidedDescale`. It runs one pass with prompts 1, 2, 4, 8 and 5, and stores a
record. The cooldown and the rinse have a planned pause of 10 s. Prompt 8 opens
one time in the rinse, and a short pause without a known end comes after it.
At prompts 2, 4 and 5 `tankCheck` goes 2, 3, 4 and then 1, and at prompt 8 it
goes 3, 4, 1; each value stays 2 s. Prompt 4 ends with 6 in place of 1. Action 9
opens prompt 6 at prompts 4 and 5, and action 1 goes back.
It checks the client workflow, not flow, heat or water.

## Group cleaning

A Bengle that knows the group cleaning runs it itself: a clean run with cleaner
in a blind basket, and a rinse run. The machine owns the steps, the pressures
and the limits. It refuses a start that it cannot do.

Decaid reads bit 0x8 of `FeatureCaps` at each connection. A failed read counts
as no support. With support, `GET /api/v1/machine/capabilities` lists
`groupCleaning`. Decaid writes no app flag for it. Without support the routes
return 404.

1. **Start only on explicit user action.** Send
   `POST /api/v1/machine/cleaning/start` with `{"run":"clean"}` or
   `{"run":"rinse"}`. A 202 means that the request was sent. The run is on when
   the machine state is `cleaning`, in both runs.
2. **Follow the status.** Read `GET /api/v1/machine/cleaning` about once a
   second. `run` tells the two runs apart. Show an unknown `stage` as cleaning.
3. **Stop with `PUT /api/v1/machine/state/idle`.** The machine still does its
   safe end.
4. **Say that the portafilter is safe to open** only when `safeToOpen` is true.
5. **Ask for a rinse run** while `rinseNecessary` is true, also after a stop.

## Refused start

`GET /api/v1/machine/start-refusal` gives the last start that a Bengle refused,
of any kind. Read it one time after the machine connects and keep `count`. Read
it again after a start. A new `count` is always a start that did not happen, and
`reason` tells why. Reason 108 is not a refusal: the machine waits for a finger
on the GHC, and `count` does not change. While the reason is 108, read again
about one time each second, until the reason changes: 0 is the end of the wait,
109 means that no finger came and nothing started. Do not read it just before a
start, because the read delays the start.
Firmware without this report gives 0 in every field.

The machine also sends the `StartRefused`, `CleanStatus` and `ProfileUpload`
rows with no read.
A read of any row must take only a reply with its own address.

## Silent scale

Bit 3 (`0x08`) of `Flags` in the `0xA013` sample says that the machine has no
fresh data from its scale. The machine then sends weight 0, which is not a
measured weight. The bit is also set from a start of the machine until the first
scale data. Sleep, tare and calibration do not set it.

Both scale feeds send the bit as `stale`. During a shot, the first sample with
the bit has the same effect as an external scale that disconnects: `scaleLost`
is true until the shot ends. The firmware also does not use its stop at weight
again in that shot, even when the bit clears.

## EBus tap

Bengle composite devices with VID `0x2e8a`, PID `0x000a`, product name
`Bengle`, and logical USB interface 2 expose the EBus tap sensor. Interface 0
retains the machine identity; Android opens paired bulk-data interface 3 while
preserving logical interface-2 identity.

Each serial read chunk is emitted as base64 bytes without framing,
compression, capture, or upload behavior. Writes send decoded bytes unchanged.
The transport asserts DTR, permits one reader, and reports errors as
disconnection rather than owning reconnects.

Hardware checks must confirm concurrent machine and tap discovery, independent
detach/replug behavior, duplicate-descriptor disambiguation on Android, and
byte-exact raw snapshots without discovery writes.
