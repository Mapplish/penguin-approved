# eBUS / Vaillant Register Reference

Domain knowledge about the ebusd registers exposed for this system's Vaillant
heat pump (aroTHERM-class, sensoCOMFORT VRC 720 controller, doc-ref
0020334315_06), collected while building dashboards and COP tracking. Keep
this updated whenever a new register or enum gets identified — the goal is
to stop re-deriving the same facts from scratch every session.

Live values can be pulled from the running instance via the Supervisor
proxy over SSH (see CLAUDE.md for the `penguin-pi` SSH quirks):

```
ssh penguin-pi "bash -lc 'curl -s -H \"Authorization: Bearer \$SUPERVISOR_TOKEN\" http://supervisor/core/api/states/<entity_id>'"
```

This works for entities that are **not** exposed on the "Freigegebene
Entitäten" page too (unlike the MCP `GetLiveContext` tool, which only sees
exposed entities) — most of the `hmu`/`ctlv2` power, mode and status
entities used for COP tracking are not exposed, so this is the only way to
inspect them live.

**HA values can be stale.** ebusd only polls some registers rarely (e.g.
`ctlv2 Hc1SummerTempLimit` still showed the old value in HA hours after it
was changed on the sensoCOMFORT, `last_updated` unchanged). To get the real
current value, force a bus read through the ebusd add-on's TCP command port
(hostname = add-on slug with `_` → `-`):

```
ssh penguin-pi "bash -lc 'timeout 8 bash -c \"exec 3<>/dev/tcp/b4d7ad18-ebusd/8888 && printf \\\"read -f -c ctlv2 Hc1SummerTempLimit\\\\n\\\" >&3 && timeout 5 head -n1 <&3\"'"
```

This forced read does **not** push the new value into the HA entity.

### Polling resolution

The `hmu` live values (`flowtemp`, `currentconsumedpower`,
`currentyieldpower`) only update about every 24 min, and
`rundatastatuscode` can miss short state changes entirely. When counting
compressor cycles, use the `runstatscompressorstarts` counter instead. It
records every start.

The polls are staggered: `flowtemp` and the power values arrive ~40 s
*before* `rundatastatuscode` in each cycle, so a status-gated flow value
can pair a new flow reading with the previous cycle's status (seen
2026-10-18: compressor already off, status still `heat_compressor_active`,
26 °C accepted as heating flow). There is also a `heat_compressor_shutdown`
status, which a naive `startswith('heat_')` check treats as heating.

**Minute-resolution alternative:** `hmu_status01_temp` (flow) and
`hmu_status01_temp_1` (return, at the heat pump) are filled passively from
the controller's own `hmu Status01` reads and update roughly every minute,
at 0.5 K resolution. `status01_temp` tracks `flowtemp` closely (31.0 vs
31.19 on 2026-10-18). Field meanings per the ebusd definition (`find -F
fields,comment -c hmu Status01`): flow, return, outside, hot water,
storage, pump state — measured by the heat pump's own internal sensors
in its hydraulic block. Compressor on/off is visible there within a minute (flow drops
to ≈ return), long before `rundatastatuscode` catches up.

`hmu_status01_pumpstate` (`off`/`on`/`overrun`/`hwc`) is the cleanest
minute-level "what is it doing" signal: `on` while space heating, `hwc`
during hot water, `off` within a minute of the compressor stopping. The
`runstatscompressorstarts` counter, by contrast, is itself only polled
every ~24 min. Observed 2026-10-18 the counter ticked 20 min after the
pump went `on` and the flow had already risen. `sensor.heizvorlauf` is
gated on `pumpstate == 'on'` for ≥ 5 min, which skips the cold-start
minutes and the hot water leftover after a `hwc` → `on` switch (55 °C
falling to 32 °C within 5 min).

### Compressor start/stop: `hmu EnergyIntegral`

`sensor.heating_ebusd_hmu_energyintegral` (°min, signed) is the controller's
degree-minute balance of flow vs. target. Only polled every ~24 min, so it
rarely catches the exact switch points, but on 2026-10-19 it read −60/−61
within a minute of each compressor start (04:28/06:30/08:32 UTC) and climbed
back to ≈ 0 by each stop. So: **start at −60 °min** (Vaillant default),
stop around 0. A forced read (`read -f -c hmu EnergyIntegral`) gives the
live value. `hmu CompressorBlocktime` (min) read 0 while idle and is
presumably the remaining minimum-off lock. The ~20 min pauses in long
cold-night cycles (2026-10-17/18) match such a lock. No hysteresis or
start-threshold *setting* is exposed in the ebusd `hmu`/`ctlv2` catalog.

Firmware per `scan result` (2026-10-19): HMU00 SW 0902, CTLV2 SW 0514.
Forums report an energy-integral bug on older HMU firmware (e.g.
351.06.07: integral counted 30 s steps as full minutes → ~2x cycles,
1.4–1.9 starts per compressor hour). Here 8569 starts / 14639 h = 0.59, so
not affected.

## Key enums

### `sensor.heating_ebusd_hmu_rundatastatuscode`

The most useful single field for figuring out *what the compressor is
currently doing*. Real-time status code from the HMU (Heizungsmanagement-
Unit) run data. Relevant values (there are ~50 total, mostly fault codes —
see the entity's `options` attribute for the full list):

| Value | Meaning |
|---|---|
| `standby` | Idle, nothing running |
| `heat_prerun` / `heat_compressor_active` / `heat_overrun` | Heating cycle: pre-run, compressor actively heating, overrun |
| `hwc_prerun` / `hwc_compressor_active` / `hwc_overrun` | Hot water (Warmwasser) cycle |
| `cool_prerun` / `cool_compressor_active` / `cool_overrun` | Cooling cycle |
| `heat_immersion_heater_active` / `hwc_immersion_heater_active` | Backup electric resistive heater running (not the compressor) — excluded from heat-pump COP calculations on purpose, since its efficiency is trivially ~1 and would corrupt the metric |
| `deicing_active` | Defrost cycle |

Used in `configuration.yaml` to gate the per-mode power sensors
(`sensor.waermepumpe_strom_*` / `sensor.waermepumpe_ertrag_*`) so energy can
be attributed to Heizen/Warmwasser/Kühlen instead of lumped together. Only
the `*_compressor_active` states are treated as "producing" — prerun/overrun
phases are pump-only and would dilute the COP.

### `sensor.heating_ebusd_hmu_setmode_hcmode`

Options: `auto`, `off`, `heat`, `water`. This is the **commanded** mode sent
to the HMU, not the live operating state — use `rundatastatuscode` for "what
is it doing right now".

### `sensor.heating_ebusd_hmu_status_hcmode`

Options: `off`, `cooling`, `heat`, `water`. Was `unknown` as of 2026-08-18
(never observed live). Might be a cleaner "current mode" signal than
`rundatastatuscode` if it turns out to be populated during actual cooling —
worth re-checking once the system has run through a cooling cycle.

### `sensor.heating_ebusd_ctlv2_hwcopmode` / `z1opmode` / `z2opmode` / `z3opmode`

Options: `off`, `auto`, `day`, `night`. Per-zone/hot-water operating mode as
set in the controller UI (Heizkreis/Warmwasser Betriebsart).

### `sensor.heating_ebusd_ctlv2_z1sfmode` / `z2sfmode` / `z3sfmode` / `hwcsfmode`

Options: `auto`, `ventilation`, `party`, `veto`, `onedayaway`,
`onedayathome`, `load`. "Sonderfunktion" special-function mode. Strongly
suspected mapping to the manual's Party/Lüften/1 Tag weg/1 Tag daheim/Laden
menu items, but not yet confirmed against the physical sensoCOMFORT display.

### HP volume flow: `hmu BuildingCircuitFlow`

Exists in the ebusd hmu config but is not polled by default (`find` shows
"no data stored"). A forced read (`read -f -c hmu BuildingCircuitFlow`)
returns raw `ff07` = **2047 l/h**, constant across repeated reads while
heating (2026-10-31, building pump `RunDataBuildingCPumpPower` = 50 %).
2047 = 0x7FF looks like a placeholder, but the installer live monitor on the
display shows the same **2047 l/h** — confirmed as the value the HP itself
uses. (Energy balance from `CurrentYieldPower` 4.2 kW and the 2.5 K spread
gives ~1450 l/h, but the spread only has 0.5 K resolution and the yield is
the HP's own estimate, so that check is weak.) `hmu FlowPressure` had no
data on 2026-10-31.

Re-read 2026-11-09 (outdoor ~6 °C, compressor running, pump still 50 %):
**2086 l/h**, stable over 5 reads in 50 s. A value other than 2047 rules out
the 0x7FF-placeholder theory, so this is a real measurement. `hmu FlowPressure`
now answers too: 1.52 bar. HA history 10-17..11-04 for
`rundatabuildingcpumppower`: always 50 % while heating (`pumpstate` on),
100 % during hot water (`hwc`), so the pump has no outdoor-dependent modulation.

Hydraulic context: per the installer's schematic (Systemschema 8) the MPS 40
buffer is a 4-port separator between the HP circuit and the heating pump R1,
so `status01_temp_1` is the HP-side return *after* the buffer, not the
heating circuits' return (not yet verified on site).

Getting it into HA is still open: an MQTT publish of `?3` to
`ebusd/hmu/BuildingCircuitFlow/get` (meant to set poll priority 3) did not
create an HA entity within 10 min.

### Lifetime energy counters (read 2026-10-31, HP installed winter 2023)

| Register | Value | Meaning |
|---|---|---|
| `hmu TotalEnergyUsage` | 33 047 kWh | electrical consumption, lifetime |
| `ctlv2 PrEnergySumHc` / `PrEnergySumHwc` | 27 400 / 7 109 kWh | electrical, heating / hot water (sum ≈ TotalEnergyUsage) |
| `ctlv2 YieldTotal` | 80 050 kWh | heat delivered, lifetime |
| `ctlv2 PrEnergySumHcThisMonth` | 306 kWh | electrical heating, October |
| `hmu YieldHcMonth` / `YieldHwcMonth` | 1442.2 / 176.2 kWh | heat, October |
| `hmu YieldHc` / `YieldHwc` | 4 492 / 10 094 | do **not** match YieldTotal — meaning unclear |
| `ctlv2 Hc1HeatCurve` | 0.4 | heating curve HC1 (`AdaptHeatCurve` = no) |

Lifetime COP ≈ 80 050 / 33 047 ≈ 2.4, but October heating alone ≈ 1442 / 306
≈ 4.7. The lifetime figure likely includes poorly tuned early operation
(optimization started 2024) and possibly backup heater energy. Not yet
verified against the display.

## Open verification items (unconfirmed against the physical display)

These dashboard labels are marked "(ungeprüft)" in
`homeassistant/dashboards/waermepumpe.yaml` because no exact wording match
was found in the manual/Fachhandwerker documentation. Live values as of
2026-08-17:

| Entity | Dashboard label | Live value | What to check on-device |
|---|---|---|---|
| `sensor.heating_ebusd_ctlv2_z1sfmode` / `hwcsfmode` | Sonderfunktion-Modus | `auto` (both) | Menü → Heizkreis 1 / Warmwasser → Sonderfunktionen |
| `sensor.heating_ebusd_ctlv2_z1quickvetotemp` | Kurzzeit-Veto-Temperatur | 21°C | Does the Party special function propose/show 21°C? |
| `sensor.heating_ebusd_ctlv2_z1holidaytemp` | Urlaubstemperatur | 15°C | Menü → Heizkreis 1 → Abwesenheit/Urlaub |
| `sensor.heating_ebusd_ctlv2_hc1excesstemp` | Überschusstemperatur | 0.0 K | No menu item found in either manual — likely stays unverified |
| `sensor.heating_ebusd_ctlv2_hc1heatcurveadaption` | Heizkurve-Adaption | 0.0 | Likely an internal diagnostic value, not a menu item (consistent with `AdaptHeatCurve: no`) |

Also confirmed: the additional Fachhandwerker-level parameters in the manual
(Bivalenzpunkt, Legionellenschutz-Zeit/Tag, Speicherladung Hysterese/Offset,
Systemschema-Code, Kreisart) do **not** exist as HA entities on this
installation — the ebusd config doesn't expose those registers. Adding them
would require extending the ebusd configuration itself.

**Kühlen/cooling COP is unverified end-to-end**: it's unknown whether
`sensor.heating_ebusd_hmu_currentyieldpower` reports meaningful values during
a cooling cycle (vs. only being populated for heating). Can only be checked
once the system actually runs `cool_compressor_active` — worth revisiting
once cooling season data exists.

## HA YAML gotcha: entity_id ≠ slugify(name) the way you'd expect

Not eBUS-specific, but discovered while wiring this up and worth keeping
here since it directly affects how new registers should be named. Home
Assistant's `slugify()` strips diacritics via Unicode NFKD decomposition +
ascii-ignore encoding — it does **not** transliterate German umlauts
(ä→ae, ü→ue, ö→oe) the way a human would. `"Wärmepumpe"` becomes
`"warmepumpe"`, `"Kühlen"` becomes `"kuhlen"`. Since entity_id is derived
from `name:` at first creation (not from `unique_id:`), any sensor whose
`name:` contains an umlaut will get a less-obvious entity_id than expected —
and once registered, that entity_id is sticky; renaming `name:` later does
**not** change it, only `unique_id:` forces re-registration under a new id.

Rule of thumb for this repo: give internally-referenced sensors (ones read
by *other* sensors' Jinja, or targeted by dashboards) ASCII-only `name:`
values (e.g. "Waermepumpe", "Kuehlen"), and keep the pretty German spelling
in dashboard-level `name:` overrides instead, where it's just a display
string with no entity_id consequences. Always run
`python scripts/check_config.py` before deploying — it catches exactly this
class of mismatch.

### Night setback (Z1NightTemp/Z1OpMode) and compressor start threshold — research 2026-12-29

Sources: [archived ctlv2 CSV][csv-ctlv2] (the naming scheme this install
uses: `z1NightTemp`, `Hc1AutoOffMode`, `opmode` with `day`/`night`),
[archived `_templates.csv`][csv-tpl], [archived hmu CSV][csv-hmu],
[archived ehp CSV][csv-ehp], [current `15.ctlv2.tsp`][tsp-ctlv2] /
[`_templates.tsp`][tsp-tpl] / [`08.hmu.tsp`][tsp-hmu], Vaillant
[sensoCOMFORT VRC 720/3 manual 0020334315_06][man-vrc] (cited as "VRC"),
[aroTHERM plus/uniTOWER install manual 8000038009_01][man-aro] (cited as "ARO").

**Q1 — Night setback**

Registers (archived ctlv2 CSV, verbatim):
- `r;w,,z1NightTemp,Absenktemperatur Zone 1,,,,0900,,,tempv,,,night setpoint for zone 1`
- `r;w,,z1DayTemp,Solltemperatur Zone 1,,,,2200,,,tempv,,,day setpoint for zone 1`
- `r;w,,z1OpMode,Betriebsart Zone 1,,,,0600,,,opmode,,,operation mode of zone 1`;
  `opmode,UIN,0=off;1=auto;2=day;3=night`
- `r;w,,Hc1AutoOffMode,AutoOffMode Heizkreis 1,,,,0E00,,,offmode,,,operation of Hc1 during the lowering time;`
  + `no influence if room temperature modulation is set to thermostat`;
  `offmode,UIN,0=eco;1=night`
- `r;w,,Hc1SummerTempLimit,...,1400,,,tempv,,,if outside temperature > summer limit => heating is OFF;applies to comfort and night setback setpoint`
- `r;w,,Hc1RoomTempSwitchOn,...,1500,,,rcmode`; `rcmode,UIN,0=off;1=modulating;2=thermostat`
- `r;w,,z1SFMode`, `z1QuickVetoTemp` (0800) etc. as in the enum section above.

Behaviour (Vaillant manual; mapping register ↔ menu item is **[inference]**,
the CSV comments don't name menu items):
- `Hc1AutoOffMode` = the installer's "Absenkmodus: Eco / Normal" (ctlv2 ≙
  `eco`/`night`; VRC PDF p. 17: "Absenkmodus: Eco / Normal", factory **Eco**). VRC PDF p. 17:
  *Eco* = "Die Heizfunktion ist ausgeschaltet und die Frostschutzfunktion ist
  aktiviert. Bei Außentemperaturen die länger als 4 Stunden unter 4 °C sind,
  schaltet der Systemregler den Wärmeerzeuger ein und regelt auf die
  Absenktemperatur"; *Normal* = "Die Heizfunktion ist eingeschaltet. Der
  Systemregler regelt auf die Absenktemperatur: °C."
- Both apply only "outside the time windows" and require
  `MENÜ | REGELUNG | Zone | Heizen | Modus: Zeitgesteuert` (VRC PDF p. 17). VRC
  p. 8: "Im Absenkmodus: … Eco: Die Heizung ist außerhalb der Zeitfenster
  ausgeschaltet. Der Frostschutz ist aktiviert. … Normal: Die Absenktemperatur
  gilt außerhalb der Zeitfenster." Mapping to `z1opmode`: `auto` ≙ Zeitgesteuert,
  `day` ≙ Manuell (permanent `z1DayTemp`), `off` ≙ Aus (frost protection) — **[inference]**
  from register names + VRC PDF p. 8 menu (Manuell/Zeitgesteuert/Aus). `night`
  forces the night setpoint permanently **[inference]**, no manual text.
- So `z1NightTemp` is a **room setpoint** (VRC PDF p. 4: "Absenktemperatur ist die
  Temperatur, die außerhalb der Zeitfenster in den Wohnräumen nicht
  unterschritten werden soll"), but with Eco (`eco`) it is *not* held: heating is off
  and the setpoint only matters for frost protection (4 °C/4 h rule above).
  The summer limit (`Hc1SummerTempLimit`, now 13 °C) switches heating off for
  *both* day and night setpoints (CSV comment).
- Window temperature: the weekly timer slots carry their own temperature
  (`Z1Timer_<Day>N_SlotTemp`), so inside a slot that value, not `z1DayTemp`,
  is presumably the setpoint **[inference]** (VRC PDF p. 4–5, §2.9: "Jedem Zeitfenster können Sie eine
  andere Wunschtemperatur (3) zuordnen"). `z1ActualRoomTempDesired` (CSV: "current room setpoint
  considering all basic conditions passed to the control algorithms") is the
  effective answer.
- No dedicated "setback active now" flag exists in the ctlv2 CSV. The current
  `15.ctlv2.tsp` is a different (VRC 720/3-derived) model: it has no
  `Z1NightTemp`/`Z1DayTemp`/`AutoOffMode`; it has `Z1SetbackTemp` (5–30 °C),
  `Hc1SetbackMode` (`offmode2`: `eco: 0, normal: 1`) and `opmode2`
  (`off: 0, auto: 1, manual: 2`). Which scheme your ebusd loads is decided by
  its config version; the entity names here (`z1nighttemp`, `hc1autooffmode`)
  say the CSV scheme.

Read to decide "is setback active right now" (all read-only):
1. `z1opmode`: only `auto` can be in setback; `day` = never (except holiday/veto).
2. `z1sfmode` (`auto` required; `party`/`veto`/`onedayaway`... override) and `z1quickvetotemp`/`z1quickvetoendtime`.
3. `z1actualroomtempdesired`: equals `z1nighttemp` ⇒ setback; equals the slot temp / `z1daytemp` ⇒ not.
4. `z1timer_<today>N_htm`/`_htm_1`/`_slottemp` (slot window) vs. local time.
5. `hc1autooffmode` (what setback does) + `hc1summertemplimit` vs. outdoor temp.
6. `hc1actualflowtempdesired` / `hmu` flow-setpoint as the end effect.

Live 2026-12-29 ~06:30 (`pi_states.sh`): `z1opmode`=**day**, `z1actualroomtempdesired`=21,
`z1daytemp`=21, `z1nighttemp`=15, `hc1autooffmode`=**night** (= Normal),
`z1sfmode`=auto, `hc1summertemplimit`=13, `hc1roomtempswitchon`=off, timer slot Mon–Fri
06:00–22:00 @ 20.0 °C (Sat slot values `unknown`, Sun 07:30–22:00 @ 20.0).
⇒ **Night setback is currently not active**: mode `day` holds 21 °C round the clock,
timer and `z1NightTemp` are ignored **[inference, per above mapping]**. Were it set to `auto`, Normal mode would
heat to 15 °C outside the slots, and the slot temp (20 °C) differs from `z1daytemp`.

**Q2 — Compressor start threshold**

- **hmu (this install): not settable, not readable as a setting.** Only
  `r,,EnergyIntegral,current energy integral,,,,21,,,integral` (read, °min) plus
  read-only `CompressorHysteresisHc` (`F83443`, "Compressor hysteresis central
  heating (°K)"), `CompressorHysteresisCooling` (`86353F`), `HwcChargeHysteresis`
  (`8F3539`) and `HeatCurve` (`8F352D`) in [08.hmu.csv][csv-hmu]; same in
  [08.hmu.tsp][tsp-hmu] (`@inherit(r_3)`, no write model; only `ws_*` test/monitor enables
  are writable). These B509 reads return the current *hysteresis in K* [inference: that's the "Kompressorhysterese" of ARO §11.2]; no
  integral-threshold row exists. No `CompressorBlocktime` row in the CSV/tsp
  at all (it exists on your install, so your ebusd uses a newer file than the archived one).
- **ctlv2/ctlv3:** no hit for integral/compressor/hysteresis other than
  `CylinderChargeHyst` (hot water) and energy counters ([ctlv2 CSV][csv-ctlv2], [ctlv2 tsp][tsp-ctlv2]).
  `15.ctlv3.tsp` could not be verified (fetch returned no body) → Open.
- **ehp (different Vaillant HP family, flexoTHERM/geoTHERM; not your hmu):** *does* expose
  `r,,Integral,...,8000,,,integral,,,actual energy balancing integral` and **writable**
  `r;wi,,CompIntegral,Integral_Comp_Start,,,,7C00,,,integral,,,integral at which compressor should start`,
  `r;wi,,CompHysteresis,...,7D00,,,temp`, `BackupIntegral` (7F00), `BackupHysteresis` (7E00)
  ([08.ehp.csv][csv-ehp]). Shows the concept is on eBUS for ehp, but the IDs
  don't apply to hmu.
- **Where it is set (Vaillant):** diagnostic code **D.230 "Kompressorstart Heizen ab"**:
  "Energieintegral in °min, -120 bis -30 °min, Werkseinstellung: -60 °min"; cooling
  **D.233 "Kompressorstart Kühlen ab"**: 30 to 120 °min, factory 60 °min (ARO, table
  D.8 Diagnosecodes, PDF p. 47). Path: `MENÜ | EINSTELLUNGEN | Fachhandwerkerebene`
  → code **17** (ARO §7.1.3) → `Diagnosecodes | 200 - 299 | D.230`. Live value:
  Datenübersicht "Energieintegral Kompr." / D.033. Related: D.245 "Sperrzeit
  maximale Dauer". Principle (ARO §11.1 Energiebilanzregelung): the integral is "aufsummiert"
  each minute; "Wenn ein eingestelltes Wärmedefizit (WE = -60°min im Heizbetrieb)
  erreicht wird, dann startet die Wärmepumpe … (Integral = 0°min) … abgeschaltet."
  This confirms the −60/0 behaviour observed on 2026-10-19 above.
  Caveat: ARO is the aroTHERM *plus* / uniTOWER manual; your aroTHERM split
  HMU00 SW 0902 menu may differ slightly **[inference]**. The −120…−30 range
  is the manufacturer's; the −100 °min test in `energy_integral_tuning_idea`
  stays inside it.
- Supporting evidence only (forum, not authoritative): [haustechnikdialog thread](https://www.haustechnikdialog.de/Forum/t/260734/Vaillant-Arotherm-Problem-Energieintegral-?PostSort=1&page=2)
  reports a Vaillant statement that the integral is in practice summed every 30 s with the
  full difference.

**Corrections to the section above:** "No hysteresis or start-threshold
*setting* is exposed in the ebusd `hmu`/`ctlv2` catalog" is right for
setting/writing; but read-only `CompressorHysteresisHc` exists in `hmu` (and writable
`CompIntegral`/`CompHysteresis` exist in `ehp`, irrelevant here).

**Open**
- Read `hmu CompressorHysteresisHc` (`read -f -c hmu CompressorHysteresisHc`) to see which value it returns and compare with display (D.230 / Kompressorhysterese).
- Verify on the display that Absenkmodus (Installer menu) = `eco`/`normal` ↔ `Hc1AutoOffMode` (`night`) and what `z1opmode=day` shows under MENÜ | REGELUNG | Zone | Heizen | Modus (expect "Manuell").
- Behaviour of `z1opmode=night` and whether `z1actualroomtempdesired` shows 15 in setback: not documented; check at next switch to `auto`.
- `15.ctlv3.tsp` not inspected; exact printed page numbers of ARO D.230 (PDF p. 47 → printed ≈ 46).
- Saturday timer slots read `unknown` (not polled/empty), so the Saturday window is unverified.

[csv-ctlv2]: https://raw.githubusercontent.com/john30/ebusd-configuration/master/archived/en/vaillant/15.ctlv2.csv
[csv-tpl]: https://raw.githubusercontent.com/john30/ebusd-configuration/master/archived/en/vaillant/_templates.csv
[csv-hmu]: https://raw.githubusercontent.com/john30/ebusd-configuration/master/archived/en/vaillant/08.hmu.csv
[csv-ehp]: https://raw.githubusercontent.com/john30/ebusd-configuration/master/archived/en/vaillant/08.ehp.csv
[tsp-ctlv2]: https://raw.githubusercontent.com/john30/ebusd-configuration/master/src/vaillant/15.ctlv2.tsp
[tsp-tpl]: https://raw.githubusercontent.com/john30/ebusd-configuration/master/src/vaillant/_templates.tsp
[tsp-hmu]: https://raw.githubusercontent.com/john30/ebusd-configuration/master/src/vaillant/08.hmu.tsp
[man-vrc]: https://www.vaillant.de/api/download/product/de/betriebs--und-installationsanleitung_sensocomfort_1506246.pdf
[man-aro]: https://kontakt.vaillant.de/produkte/neue-arotherm-plus/8000038009-01-3055296.pdf
