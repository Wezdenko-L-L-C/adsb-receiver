# Building the rig

Both rigs run Raspberry Pi OS Lite (64-bit) and the same decoder. What differs is where the clock
and the position come from, and what else is along for the ride.

➡️ **Read [§2](#2-two-rigs-not-one) before buying anything.** The parts lists diverge, and one rig
does not need the GPS at all.

---

## 1. Which Pi

**A Pi 4 is comfortable; a Pi 3 or Zero 2 W will do.** ADS-B decoding is not demanding — an RTL-SDR
at 2.4 MSPS costs roughly half of one core on a Pi 4. The 🎒 portable here is a Pi 4; the 🏠 home
stationary is a **Pi 5** that boots from an NVMe drive ([§3c](#3c--stationary-additions)).

If you are building both rigs, the natural split is **more RAM → stationary**: it runs `tar1090`,
an NVMe-backed archive, a feeder client and a second radio's decoder together. The portable rig runs a
decoder, ~~an uploader~~ *an archive writer (corrected 2026-10-10: `bin/adsb-writer` records on the
🎒 portable, ~~and no uploader is written~~; corrected 2026-12-25: the uploader is written, and is
installed on the 🏠 stationary only)* and
(optionally) `rtl_airband`, which is comfortable in 1 GB.

⚠️ **Power is the real constraint, not RAM.** A Pi 4 pulls ~3–5 W idle and more with an SDR
attached, and it is fussy about undervoltage — a weak supply causes decode dropouts **that look
exactly like antenna problems**. Budget a source that genuinely holds **5 V / 3 A** for a Pi 4; a
Pi 5 takes its own official supply ([§3c](#3c--stationary-additions)). If the rig
becomes something you carry regularly, a Pi Zero 2 W does the same job on a fraction of the power.

---

## 2. Two rigs, not one

These are two machines that happen to share a decoder.

| | 🎒 **Portable** | 🏠 **Stationary** |
|---|---|---|
| **Job** | Log tracks at the location you are shooting from | Continuous archive, feeding, ACARS harvesting |
| **Runs for** | Hours, on battery | 24/7, on wall power |
| **Position** | ⚠️ Changes every session | ✅ Constant — survey once, put it in config |
| **Network** | ⛔ None | ✅ Yes |
| **Antenna** | Magnetic-mount whip on a car roof | Collinear (e.g. FlightAware 26") up a mast |

*Added 2026-10-10: the **Job** row is no longer the whole split. Both rigs archive everything, for
matching to photographs by UTC time. The 🎒 portable records onto its own
archive drive, and the data is moved off by a pull from your workstation over your home network
([§7](#7-software)).*
*Update 2026-11-11: the pull is live by default. The writer keeps recording, and only the files it
has closed move; `tools/pull-archive --end-session` is the pull that ends the recording session.*

### ⭐ The two rigs want opposite things from GPS

[§6](#6-the-clock-gps-and-an-rtc) argues that GPS is *not optional*. That argument is **entirely a
portable argument**, and it is worth understanding why it collapses indoors:

> *"It gets time from NTP over the network, and in the field there is no network."*

At a house there **is** a network. NTP over it gives ~1–10 ms — **better than a USB GPS puck's
~100 ms** — and the station's position is a number you measure once.

➡️ **The stationary rig needs neither the GPS nor the RTC.** Skip both; save the money and the USB
port. ⛔ Do not copy the portable parts list onto the roof rig out of symmetry.

### ➡️ Build the portable one first

It is the rig that produces something you cannot get back. An archive started later loses nothing
but history, whereas a session you went out and shot without a logger running is gone for good.

⚠️ **A friend's roof is a second site, not a spare shelf.** It has to run unattended — headless,
auto-restarting, reachable over something like Tailscale — on somebody else's power and internet.
⛔ **And the station position is their home address.** It lands in your data and, through an
archive, potentially in anything you publish from it. Agree it with them before the antenna goes
up, not after.

*Added 2026-10-10, updated 2026-10-11: Tailscale keys expire, and the 🏠 remote stationary's pre-ship checklist has key expiry
disabled before the rig moves.
⚠️ Unverified: that the default expiry is 180 days.*

---

## 3. Parts

Buy the shared core once per rig, then only the additions for the rig you are building.
⛔ **[§3d](#3d--the-second-radio--either-rig) is a later order, not part of the first one** — see
[§8](#8-build-order).

### 3a. Shared core — both rigs

| # | Part | Notes |
|---|---|---|
| 1 | 🎒 **Raspberry Pi 4** (3 or Zero 2 W also fine); 🏠 **Raspberry Pi 5** | See [§1](#1-which-pi) |
| 2 | **microSD, 32 GB, A2 / high-endurance** | Cheap cards are the usual cause of "it stopped working". 🏠 The Pi 5 boots from its NVMe drive instead (part 8 in [§3c](#3c--stationary-additions)), but it needs a card once, to write that drive ([§8](#8-build-order), step 4c) |
| 3 | **1090 MHz SDR** — FlightAware Pro Stick Plus~~, or RTL-SDR Blog **V4**~~ | ⭐ Best is a stick with a **built-in 1090 filter + LNA**. The V4's triple-tuned front end notches broadcast FM and DAB, which is most of what swamps a generic dongle near a city — but it carries **no 1090 SAW filter**, so a **1090 bandpass** inline is still the ADS-B upgrade. ⛔ A broadcast-AM reject high-pass is *not* that filter: it cuts below ~2 MHz and does nothing at 1090. ⛔ **A V4 needs current drivers — [§4](#4-drivers-first)**. *Added 2026-10-10: ⚠️ counterfeit V4s are sold, Amazon included; the stick first used here was an R820T2 board in a printed V4 case. Its EEPROM strings read the same as a genuine V3's, so the tuner name is the only tell: the hand check in [§8](#8-build-order) step 0. Buy from RTL-SDR Blog or a seller listed on rtl-sdr.com.* *Corrected 2026-10-10: struck ", or RTL-SDR Blog V4" from the part. A genuine V4 was not available to the builders, and RTL-SDR Blog has posted an end-of-line notice for it (<https://www.rtl-sdr.com/rtl-sdr-blog-v4-end-of-line/>). The 🎒 portable runs on a genuine RTL-SDR Blog V3, an R820T2 stick, on the packaged driver. The V4 notes in this row stay, for a V4 already in hand, and so does the counterfeit warning: counterfeit V4s are still sold.* |
| 4 | **Coax + the right adapter** | ⚠️ Check connectors before ordering — FlightAware antennas are **N-female**, the sticks are **SMA-female**. You want an N-male → SMA-male cable, not a stack of adapters |
| 5 | **Heatsink case, with a fan** | A Pi 4 throttles under sustained load, and [RADIOS.md](RADIOS.md) gives it real work. 🏠 The Pi 5's case is with part 8 in [§3c](#3c--stationary-additions) |

### 3b. 🎒 Portable additions

| # | Part | Notes |
|---|---|---|
| 6 | **Magnetic-mount 1090 whip** | For a car roof. ⛔ A 26" collinear is the wrong antenna to carry and the wrong one to mount in a hurry. ⚠️ These are usually **MCX** — check the bundled MCX→SMA adapter presents **SMA male**, since the dongle's connector is SMA female |
| 7 | **USB-C power bank, genuine 5 V 3 A** | See [§5](#5-power-portable-only). ⚠️ Undervoltage looks like bad reception |
| 8 | **USB GNSS receiver** — ⭐ **GlobalSat BU-353N5** | ⛔ Portable only. ⭐ Magnetic mount on a ~1.5 m lead, so the antenna goes where the sky is — which a HAT cannot do. [§6c](#6c-which-gnss-puck) for why the N5 over the older S4. *Added 2026-10-11: ⚠️ the 🎒 portable carries a GlobalSat **BU-353N**, not this N5. Both of its labels read BU-353N, with no N5 and no IP rating (photographed 2026-10-11). [§6c](#6c-which-gnss-puck)'s case for the N5 does not describe the puck on the rig. This note records what is fitted; what to buy is not ruled.* |
| 9 | **A genuine DS3231 RTC board** — ⭐ the **Adafruit PiRTC DS3231** (product 4282, $15.95) | ⛔ Portable only. ⭐ [§6b](#6b-gps-alone-does-not-close-it) — the half of the clock problem GPS does *not* solve. ⚠️ DS3231, **not** DS1307. ⚠️ It takes a **CR1220** coin cell, which is **not included**. ⚠️ The common ZS-042 board instead: [§6b](#6b-gps-alone-does-not-close-it), fix its charge path before fitting |
| 10 | **A bag that fits it all, and short USB extension leads** | Dongles need spacing ([RADIOS.md §5](RADIOS.md#5-what-a-second-dongle-does-to-the-pi)), and a rig you dread packing is a rig you leave at home |

*Added 2026-10-10: and **a USB flash drive for the archive**, at least 8 GB, in a black USB 2 port. The 🎒 portable archives everything
onto it ([§2](#2-two-rigs-not-one)). On a first build the one command formats it as ext4, under the
strict rule in [§8](#8-build-order); a drive it refuses is formatted by hand.*

### 3c. 🏠 Stationary additions

| # | Part | Notes |
|---|---|---|
| 6 | **FlightAware 26" antenna + mast/mount** | ⭐ **Height beats everything else you can buy.** Outdoors and high is worth more than any filter or LNA |
| 7 | **Outdoor-rated coax, as short as the run allows** | ⚠️ Loss at 1090 MHz is brutal — LMR-400 over RG-58 for anything past a few meters, and put the LNA at the *antenna* end (the dongle's bias tee can power it) |
| 8 | **NVMe drive, in a Pi 5 case that holds one** — here a SunFounder Pironman 5 | The rig boots from it, and the archive is a separate ext4 partition on it, labeled `adsb-archive`, made by hand when the drive is imaged ([§8](#8-build-order), step 4c): no step makes or formats it. Step 30 also takes a partition on another NVMe drive, or a USB drive on a USB 2 link. ⛔ Do not run a continuous archive onto the SD card. ℹ️ The case maker's fan and display software is not installed here; the larger case fans turn without it, and 25–29 °C was seen |
| 9 | **Wall power supply — the official one for your Pi** | The Pi 5's own supply for a Pi 5; the 5 V 3 A one is a Pi 4's. Not a phone charger. Undervoltage is the same failure as in the field, just permanent |
| 10 | ⛔ **Not** a GPS, and **not** an RTC | [§2](#2-two-rigs-not-one) — it has a network and a position that never moves; its clock is NTP only (`20-stationary-clock`). 📋 A GPS board for it is planned, not built |

*Added 2026-10-10, from the remote-site design's
recovery layers: **a smart plug**, controlled from your phone through the vendor's cloud and
⛔ deliberately not through Tailscale, so it still works when Tailscale is what broke; ~~and, to boot
from the USB SSD with no SD card, **a powered hub or a low-draw SSD enclosure**. ℹ️ The stationary
hardware itself is not settled yet.~~*
*Corrected 2026-12-23: the home stationary is built, a Pi 5 that boots from the NVMe drive in part
8, so there is no USB SSD to power.*

### 3d. 📻 The second radio — either rig

⛔ **Do not buy this with the first order.** [§8](#8-build-order) step 5 is deliberate: a second
radio goes on only once the base rig is boring, because adding dongles is exactly what
destabilizes a working receiver. Ordering it early does not make that step arrive sooner — it just
puts a dongle in a drawer.

➡️ *Which* radio goes on *which* rig, and why, is [RADIOS.md](RADIOS.md). This is only the list.
🎒 Portable is 1090 + airband; 🏠 stationary is 1090 + ~~VDL2~~ 978 MHz UAT. ~~⛔ Neither rig runs three dongles.~~
*Corrected 2026-10-10: the second radio is a slot, populated per site and possibly more than once,
not one purchase. A stationary site may run
several; the real limit is CPU, about three radios on a Pi 4,
and each slot goes on only once the one before it is boring.*
*Corrected 2026-12-23: on the 🏠 home stationary, 978 MHz UAT comes first and VDL2 stays a later
option. 978 was heard there in a hand test that day, with a FlightAware orange stick, a 978 antenna,
a 978 MHz filter and a powered hub. `setup/steps/12-uat-decoder.sh`
installs it where `station.yml` sets `dongles.uat` (2026-12-25: running on a Pi 5). That rig is a Pi 5, and the
three-radio figure above is a Pi 4's.*

⚠️ **With two sticks in, give each its own EEPROM serial**
([RADIOS.md §5](RADIOS.md#5-what-a-second-dongle-does-to-the-pi) rule 2). `10-decoder` opens the 1090
stick by the serial in `station.yml`'s `dongles.adsb`, and stops if none, or more than one, has it.

| # | Part | Notes |
|---|---|---|
| 11 | **A second RTL-SDR** | 🎒 airband, 🏠 978 MHz UAT (VDL2 later). ⭐ If you own a filtered stick **and** a V4, the filtered stick stays on 1090 and the V4 does the VHF work — a general-purpose dongle is a good VHF radio and a middling 1090 one ([RADIOS.md §1](RADIOS.md#1-each-radio-is-its-own-dongle)) |
| 12 | **A VHF antenna** — 🎒 RTL-SDR Blog dipole kit, 🏠 discone (e.g. Diamond D130J) | ⛔ Your 1090 collinear is **deaf** at 118 MHz; it is cut for 1090 and nothing else. The dipole kit is half-wave at 120 MHz with each leg at ~60 cm, and you may already own one. A discone feeds airband **and** VDL2 off one antenna ([RADIOS.md §2](RADIOS.md#2-your-1090-antenna-will-not-hear-any-of-this)). 🏠 For VDL2, not 978 UAT: the 978 hand test used a 978 antenna |
| 13 | **FM band-stop / notch filter** (~$12) | For the VHF radios; the 978 hand test used a 978 MHz filter. ⚠️ **Not** the broadcast-AM high-pass, which cuts below ~2 MHz and is irrelevant here. The front-end killer near an airport is **FM broadcast at 88–108 MHz**, immediately adjacent to airband |
| 14 | **Powered USB hub** | ⛔ **Required on the 🎒 portable rig.** Each dongle draws ~300 mA and a Pi 4's entire USB budget is ~1.2 A — two dongles *plus* the GPS puck is over it. The symptom is undervoltage, which [§1](#1-which-pi) warns looks exactly like an antenna problem. ℹ️ The 🏠 stationary rig has wall power behind it and no puck, so it has slack — but this is still the first thing to try if a second dongle destabilizes it |

⚠️ **Short USB extension leads, on both rigs.** Stacked directly, dongles heat each other and
drift, and the lead also moves them off the Pi's own USB noise
([RADIOS.md §5](RADIOS.md#5-what-a-second-dongle-does-to-the-pi) rule 3). 🎒 The portable list
already carries them as part 10; 🏠 the stationary one does not, so add them here.

⚠️ **🎒 Recompute the power budget before ordering.** A second dongle and a hub take the worked
example in [§5](#5-power-portable-only) from ~12 hours to ~9.5 — still longer than any session,
but no longer the comfortable margin a single-dongle rig enjoys.

### Optional

- **GPS HAT with a PPS pin** — sub-microsecond time instead of ~100 ms. Overkill for correlating
  photographs, and it does not buy MLAT either: `mlat-client` derives timing from the dongle's own
  sample clock, not from your GPS. ℹ️ If you want one anyway, a **Uputronics GPS/RTC HAT** bundles
  the RTC and so replaces parts 8 *and* 9 — at the cost of putting the antenna on top of the Pi
  rather than on a lead.
- **1090 bandpass filter** if you are near broadcast towers, or running an unfiltered generic
  dongle at 1090 at all.

---

## 4. Drivers first

### ⛔ The V4 fails silently on old drivers

*Added 2026-10-10: a genuine V4 was not available to the builders (§3a row 3), and the 🎒
portable runs on a genuine RTL-SDR Blog V3. Like the FlightAware Pro Stick at the end of this
section, the V3 is an R820T2 device, and it runs on the packaged driver. ➡️ This section is for a V4 you
already have.*

**Do this before anything else, and do not skip it because the dongle enumerates.**

Old `librtlsdr` builds have no support for the V4's **R828D** tuner. The result is not an error:
you get **no signals, or signals at the wrong frequency** — indistinguishable from a bad antenna, a
bad cable, or an empty sky.

⚠️ **It bites ADS-B specifically**, because `readsb` and `dump1090-fa` link against `librtlsdr`.
~~Installing either from `apt` can quietly pull an old one back in and undo the fix.~~
*Corrected 2026-10-10: on Raspberry Pi OS trixie the packaged `readsb` links no `librtlsdr` at all.
It is built without RTL-SDR support and cannot drive the stick, so `10-decoder` builds `readsb` from
source instead and never installs it from apt. On Debian forky, whose packaged `readsb` depends on
`librtlsdr0`, the concern applies again. Whether `dump1090-fa` links it is not
checked here.*

```bash
# ⚠️ This takes readsb / dump1090-fa with it — they link against librtlsdr.
#    That is the point (they get rebuilt against the new one), but do it knowingly.
# Corrected 2026-10-10: trixie's packaged readsb links no librtlsdr (see the correction above
#   this block). The readsb the one command (§8) builds from source does link it.
sudo apt purge '^librtlsdr'        # quote it: ^ is a regex for apt, not for the shell
# then remove any stale librtlsdr* left behind in /usr/lib and /usr/local/lib
echo 'blacklist dvb_usb_rtl28xxu' | sudo tee /etc/modprobe.d/blacklist-rtl.conf
# Corrected 2026-10-05: setup/steps/00-drivers.sh now writes this blacklist itself, as
#   /etc/modprobe.d/adsb-receiver-rtlsdr.conf. Skip the line above if you build with the one
#   command (§8); a hand-written file beside the step's own is harmless.
# then build current librtlsdr from osmocom/rtl-sdr, and re-check with rtl_test -t
# Corrected 2026-10-10: the one command (§8) does neither the purge nor the build above; see the
#   correction below this block.
```

*Corrected 2026-10-10: the steps the one command runs ([§8](#8-build-order)) do the opposite of
the purge and the from-source build above. `setup/steps/00-drivers.sh` installs the packaged
`rtl-sdr` from `apt` and writes the blacklist; `setup/steps/10-decoder.sh` installs `librtlsdr0` and
`librtlsdr-dev` from `apt` and builds `readsb` from source against them, the packaged `librtlsdr`
2.0.2 on trixie. No step purges
`librtlsdr` or builds it from source, and on a rig built that way the purge would remove the library
`readsb` is built against. ⚠️ The packaged 2.0.2 has not been run with a confirmed V4: the only
sticks used so far are an R820T2 counterfeit and an RTL-SDR Blog V3.*

⚠️ **Build from `osmocom/rtl-sdr`, not `rtlsdrblog/rtl-sdr-blog`.** Osmocom is the **upstream**
project; the rtlsdrblog repo is the downstream **fork**, and it has carried a broken commit that
fails to compile with an `rtlsdr_check_dongle_model` implicit-declaration error. ⛔ Get the two the
wrong way round and you are back to a silent failure, which is the entire subject of this section.

⚠️ **Not verified here:** *which* repo carries R828D support at the revision you actually clone —
that moves, and a README is not evidence. ✅ The check that settles it is `rtl_test -t` below.

✅ **Verify before trusting it:** `rtl_test -t` should name the tuner as **R828D**. If it ~~says
R820T2, or~~ reports nothing, the old driver is still in the path and every reading after this point
is worthless. *Corrected 2026-10-10: struck "says R820T2, or". A stick sold as a V4 that reports an
R820T2 on a current library may be a counterfeit, not an old driver; the one first used here was.*

ℹ️ None of this applies to a FlightAware Pro Stick — it is an R820T2 device and works with the
packaged driver.

---

## 5. Power (portable only)

ℹ️ The stationary rig runs on wall power; none of this applies to it.

Worked example, computed from the spec of an **Anker Prime 27,650 mAh / 250 W**:

| | |
|---|---|
| Pack | 27,650 mAh at 3.6 V nominal = **99.5 Wh** (~84.6 Wh usable after conversion loss) |
| Pi 4 + SDR only | ~5.5 W → ~15 hours |
| Pi 4 + SDR + GPS + wifi ([local link only](#7-software)) | ~7 W → **~12 hours** |
| ⚠️ **+ second dongle + powered hub** ([§3d](#3d--the-second-radio--either-rig)) | ~9 W → **~9.5 hours** |

✅ *Measured 2026-10-05, on that bank:* one minute after boot, with the stick, the GPS puck, the
archive drive, the fan and the RTC live and `readsb` decoding, the port read **5.1 V, 1.1 A, 5.6 W**,
and the bank estimated **14 h 36 m** at 100 %. ➡️ The ~7 W row above is conservative. ~~⚠️ One
minute is not a session: a one-hour reading, with the low-current cutoff (below) proven not to bite,
is still owed.~~ *Corrected 2026-10-14: the one-hour reading is taken, below. The cutoff half is
met only in part: it did not bite at about 4.5 W a port, and a headless Pi's near-3 W idle is still
untested.*

✅ *Measured 2026-10-14, on the same bank, for an hour:* the rig on one port and an HDMI panel on
the other each drew about **4.5 W**, about **9 W** in all, and the bank fell from 100 % to 89 % in
61 minutes, about **9 hours** from full. The Pi reported no under-voltage at any minute, and the
low-current cutoff (below) did not bite at about 4.5 W a port. ⚠️ That is not the near-3 W idle of
a headless Pi that test 1 below describes, which is still untested. Whether the bank's low-current
mode was on is not recorded.

⚠️ **A second radio is where the headroom goes** — 12 hours down to about 9.5. Still longer than
any session, but no longer the "far more than needed" a single-dongle rig enjoys.

ℹ️ At 99.5 Wh a pack like this is also under the **100 Wh airline carry-on limit**, which is worth
checking on the spec sheet if the rig travels.

⚠️ **Two things to test on the bench, not in the field:**

1. **Low-current cutoff.** Many banks switch off when draw drops below a threshold, and a headless
   Pi 4 idling near 3 W can fall under it — the rig dies twenty minutes in for no visible reason.
   Look for the bank's low-current / trickle mode (often a double-press of the button).
   ⭐ Leave it running on the bench for an hour before trusting it.
2. ⛔ **Pi 4 Rev 1.0 boards (early 2019) will not power from an e-marked USB-C cable at all.** A
   known design fault, fixed in Rev 1.2 later that year. If yours is an original launch unit and
   refuses to boot from a bank, try a plain (non-e-marked) cable before suspecting the bank. The
   revision is printed near the USB-C port.

---

## 6. The clock: GPS, and an RTC

⛔ **This section is about the portable rig only** — [§2](#2-two-rigs-not-one) explains why the
argument does not survive the move indoors.

### 6a. What the GPS is carrying

Two separate things, and only one of them is obvious:

**Position.** The receiver's own location. It sets each sample's position, and the decoder needs it
to resolve surface positions properly.

⭐ **Time — the reason it is not optional.** ⛔ **A Raspberry Pi has no real-time clock.** It gets
time from NTP over the network, and in the field there is no network. A Pi that boots somewhere
remote comes up with a clock that may be wildly wrong **and has no way to notice**.

⚠️ This matters enormously if you are joining anything else to these samples **by timestamp** — a
camera's frames, recorded audio. A logger with a wrong clock does not fail loudly. It produces a
complete, plausible track that correlates every frame to the **wrong aircraft**.

➡️ **Run `gpsd` + `chrony`** with the GPS as a time source, so the logger's clock is disciplined
from the same satellites as everything else.

### 6b. GPS alone does not close it

A GPS puck fixes the clock **only once it has locked** — a cold start is 30–60 s under clear sky,
longer against a building or inside a car. If your logger refuses to record until the clock is
disciplined (it should — see [§7](#7-software)), that wait is time stood around unable to start.

⭐ **A DS3231 does not remove that wait; it covers the time before it.** It holds wall-clock across
boots on a coin cell, so the Pi comes up already approximately right and GPS then refines it. At boot
the kernel sets the system clock from it (`hctosys`). This repo's archive writer still waits: its
unit runs `bin/clock-preflight` before each start, and that passes, with the portable's
`clock.require_disciplined: true`, only once chrony has ~~a selected, synchronized source within
`clock.max_offset_ms`~~ *a real reference and is synchronized, with its error bound within
`clock.max_offset_ms` (corrected 2026-11-12: a selected source is no longer required, so a clock
coasting on its last estimate passes while the bound holds)*, GPS in the field or NTP at home. The RTC is not one of chrony's sources: step 20
gives chrony one refclock, the puck's. ➡️ What the RTC gives is a near-right clock for the journal,
the slate and anything else that runs before the fix.

| | Gives you | Available |
|---|---|---|
| **DS3231 RTC** | A near-right system clock across a boot, with no network and no sky, for what runs before the fix. Not the start of recording | At boot, if it kept time while the Pi was off |
| **GPS** | Position, and time disciplined to ±~100 ms | After lock |

⚠️ **DS3231, not DS1307.** The 3231 is temperature-compensated at ±2 ppm; the 1307 drifts enough to
matter over a weekend. Four pins (3V3, GND, SDA, SCL) and ~~`dtoverlay=i2c-rtc,ds3231` in
`config.txt`~~ *two lines in `config.txt`, `dtparam=i2c_arm=on` and `dtoverlay=i2c-rtc,ds3231`
(corrected 2026-10-04: this named only the second; the one-command build in [§8](#8-build-order)
adds both)*. A breakout wired by four jumpers (3V3, SDA, SCL, GND) leaves the rest of the header
free, which a HAT does not. A board that plugs onto the header, such as the PiRTC below, covers some
of its pins; it can be wired off the header by jumpers instead, as below.

⭐ **The board to buy: a genuine DS3231, such as the Adafruit PiRTC DS3231 (product 4282).**
Adafruit's product page, read 2026-11-05, calls it a "genuine DS3231", lists it at $15.95, and says
it "plugs directly into your Pi's GPIO pins". ⚠️ It takes a **CR1220** coin cell, which is **not
included**; Adafruit sells one, at $0.95. ⚠️ The page does not say which pins it covers, or its I²C
address.
⚠️ **The PiRTC's cell: whether the board charges it is not stated.** Adafruit's product page, its
Learn guide and the DS3231 datasheet (all read 2026-11-05) say nothing either way. Adafruit sells a
CR1220 as the board's add-on, which suggests a primary (non-rechargeable) cell is intended; that is an
inference, not Adafruit's statement. ➡️ Check it as
the ZS-042's charge path is checked, below: as a hardware-assembly step, with the board in hand, before
it is wired to the Pi, because the hazard follows the board and no script can see it. Before fitting
a non-rechargeable cell, look for a resistor-and-diode path from VCC to VBAT, the shape of the
ZS-042's R5 and 1N4148 below.

**Wiring the PiRTC by jumpers**, when something else uses the header. Adafruit's guide (*Adding a
Real Time Clock to Raspberry Pi*, its wiring page, read 2026-11-05) says: "For the PiRTC, just place
it on the header away from the USB ports." By a reading of the Pi 4's layout, not Adafruit's
text: that is the pin-1 end of the header, and the board's female socket sits on the Pi's male
pins. So to wire it off the header:
- Use **female-to-male** jumpers: the female end on the Pi's pin, the male end into the PiRTC's
  socket, in the position that would have sat on that same pin.
- Wire 3V3 (pin 1), SDA (pin 3) and SCL (pin 5), plus a ground. The ground may go to any free GND
  pin on the Pi (pin 9 is nearest), into the socket position that sits on pin 6.
- Pin functions, by physical pin number (pinout.xyz, read 2026-11-05): 3V3 on 1 and 17; 5V on 2
  and 4; GND on 6, 9, 14, 20, 25, 30, 34 and 39; SDA on 3; SCL on 5.
- ⚠️ ~~How many pins the socket covers is not stated here. Check the board's own silkscreen labels
  before wiring. If the board shows a 5 V position, wire it to pin 2 or 4 as well.~~
  *Corrected 2026-11-13, from the 🎒 portable's board in hand (read from zoomed photos, not
  seen in person): the socket is 2×3, so on the header it would sit on pins 1 to 6. The silkscreen
  carries no pin labels and marks no 5 V position, and all six pads are round, so there is no pin-1
  mark to check.* Orient it by the board's shape instead. Its large mounting hole sits over the Pi's
  corner mounting hole, so the socket column next to that hole is pins 1 and 2; the row along the
  board's edge is the even pins, and the row toward the coin cell and the chip is the odd pins.
  ⚠️ That mapping comes from the board's geometry, not Adafruit's text. On the 🎒 portable the 5 V positions (2 and 4) are left unwired.
- For example, the 🎒 portable's case fan uses header pins (2026-11-05) and has
  no control wire (it is a cheap case with a cheap fan); ~~which
  pins, read off the board when the case is open~~ *corrected 2026-11-13: red on pin 4 (5 V), black
  on pin 6 (GND), the outer row (read from a photo), both under the PiRTC's footprint*. Whether its PiRTC is fitted:
  the note on the 🎒 portable at the end of the ZS-042 subsection below.
- ℹ️ A fan powered from the header takes its 5 V from pin 2 or pin 4, and both sit under the
  PiRTC's footprint (pins 1 to 6), so with any such case the PiRTC stays on jumpers (reasoning
  from the pinout above).
- **The 🎒 portable's jumpers, fitted 2026-11-13** (read from photos), socket position → Pi
  pin: white 1 → 1 (3V3), blue 3 → 3 (SDA), purple 5 → 5 (SCL), green 6 → 9 (GND).

#### ⛔ The ZS-042 board will try to charge a non-rechargeable cell

The common **DS3231 + AT24C32 board (ZS-042)** carries a 200 Ω resistor (R5) and a 1N4148 diode
wired to trickle-charge a **LIR2032 rechargeable**. Fit an ordinary **CR2032** and the board
force-charges a cell that was never designed to be charged — a leak and fire risk, and a
well-documented one.

➡️ **Pick one ~~before it goes in a bag~~ before the board is wired to the Pi:**
*Corrected 2026-10-04: the charging circuit is live from the moment the board is powered, not from
the moment the overlay is enabled, so this is a hardware-assembly step, done with the board in
hand. No script can check it, and the one-command build in [§8](#8-build-order) does not: it only
prints a reminder when it adds the overlay.*
- fit a **LIR2032** (rechargeable, what the board expects), **or**
- **remove R5** (or the 1N4148), after which a CR2032 is safe.

This cell advice (CR2032, LIR2032, R5) is for the ZS-042 only. For the PiRTC, see its cell
paragraph above.

*On the 🎒 portable a ZS-042 ~~is still fitted, and this is done on it~~ was fitted until
2026-11-13, and this was done on it. The diode is removed
(2026-10-11); the author has not seen the board. No script can check it, as the correction
above says. Its replacement by the PiRTC
above was decided on 2026-11-05, after the board lost time over two multi-day offs~~, and is not yet fitted~~.*

*Corrected 2026-11-13: the PiRTC DS3231 (4282) was fitted to the 🎒 portable on the evening of
2026-11-13, on a new CR1220, wired by jumpers as in "Wiring the PiRTC by jumpers" above; the ZS-042
is off the rig, and the owner kept it and its CR2032. Before the cell went in, no resistor or diode was
seen on the PiRTC, so no charge path was seen; the area under the coin holder was not seen (read
from zoomed photos, not seen in person). The ZS-042's CR2032 read 3.25 V at removal. ✅ On the first boot the chip registered as `rtc-ds1307 1-0068` and, once chrony had set
the clock, read the same second as `date -u` (read on the rig over SSH). The test the ruling set is
still open: the first dry multi-day off.*

ℹ️ Wire it to the Pi's **3.3 V** pin, not 5 V — the Pi's I²C is 3.3 V logic anyway, and it makes
the charging circuit less aggressive if you have not removed it. ℹ️ The AT24C32 EEPROM on the same
board appears at a second I²C address and is harmless.

ℹ️ **±100 ms is not a ceiling — it is far better than most uses need.** Samples land ~1 s apart at
best. This is why the PPS HAT stays optional: it improves a number that is already sufficient.

### 6c. Which GNSS puck

⭐ **The BU-353N5, not the older S4.** They are different receivers, and the N5 is not simply a
refresh:

| | BU-353S4 | ⭐ **BU-353N5** |
|---|---|---|
| Chipset | SiRFstar IV | **MediaTek AG3335MN**, 75 channels |
| Constellations | GPS only | **GPS + GLONASS + Galileo + BeiDou + QZSS + SBAS** |
| Tracking sensitivity | ~-163 dBm | -165 dBm |
| Cold start | ~35–45 s | **<33 s** (hot start <1 s) |
| Weather | Not rated | **IPX6** |
| Output | NMEA 0183 | NMEA 0183 v3.01/v4.10 — `gpsd` reads it directly |

ℹ️ The S4 is often described as a u-blox. It is not — it is SiRFstar IV.

⭐ **Multi-constellation is not a spec-sheet nicety here.** Anywhere you are likely to set up is
partial sky: buildings, perimeter fencing, and your own vehicle block a chunk of it. Four
constellations instead of one is exactly what recovers a lock in that situation, and lock time is
time you cannot start recording. IPX6 matters more than it sounds for something living on a car
roof in a hot, dry climate.

*Added 2026-10-11: ⚠️ the 🎒 portable's puck is a GlobalSat **BU-353N**, not the N5. Its top label
reads "BU-353N" and its bottom label "Model No:BU-353N", with no N5 and no IP rating on either
(photographed 2026-10-11). The N5 column of the table above, its IPX6 row included, and
the multi-constellation paragraph describe a receiver that is not on the rig.*
- *Water: the puck on the rig has no stated water rating. It is a car-dashboard model.*
- *Constellations: read over read-only SSH on 2026-10-11 at about 13:27Z. All 40 NMEA lines from
  `gpspipe -r` came from the GP talker (`$GPGGA`, `$GPGSA`, `$GPGSV`, `$GPRMC`), none from GN, GA,
  GB or GL, and gpsd's SKY report listed satellites with gnssid values 0 and 1 only (11 seen, 8
  used, a 3D fix). A reading not checked against gpsd's documentation: gnssid 0 is GPS and
  1 is SBAS, so the puck tracks GPS, plus SBAS, only.*
- *Chipset: not stated here. Reseller listings conflict on the BU-353N's chipset.*
- *This note records what is fitted. Whether to buy a different puck is not ruled.*

⚠️ **Bench check before trusting it:** the USB bridge is a **Prolific PL2303GC**. Linux support for
newer PL2303 variants arrived around kernel 5.13 — current Raspberry Pi OS is well clear, but an
older image will not enumerate it. Confirm `/dev/ttyUSB0` appears and `cgps` shows satellites.

✅ **It does not replace the DS3231.** "Hot start <1 s" is the *GPS* re-acquiring from its own
ephemeris backup. It gives the **Pi** no wall clock at boot. [§6b](#6b-gps-alone-does-not-close-it)
stands unchanged.

---

## 7. Software

**🎒 Portable — everything serves the session:**

```
  readsb  (or dump1090-fa)   → decodes 1090 MHz, writes aircraft.json ~1 Hz
  gpsd + chrony              → position, and disciplined time (§6)
  i2c-rtc (ds3231)           → wall-clock across a boot, before GPS locks (§6b)
  rtl_airband                → ATC audio on a second dongle (RADIOS.md)
  uploader (not here yet)    → reads aircraft.json + gpsd, spools to disk;
                               ships on the next network, never in the field
```

*Corrected 2026-10-10: the "uploader (yours to write)" line. ~~The uploader is not written, and its
language is not chosen; once written it ships in this repo, not as something you write.~~ The 🎒 portable
runs an archive writer, `bin/adsb-writer`, which records `readsb`'s BEAST stream onto the archive
drive, with the spool on that drive too. The data is moved off by a pull from your workstation over
your home network, `tools/pull-archive`, ~~and `uploader.endpoint` stays null~~.*
*Update 2026-11-11: the pull is live by default: the writer keeps recording, and the pull moves the
closed files under `beast/` only. Nothing writes the spool yet~~, since the uploader is not written~~;
a pull with `--end-session` ends the recording session and moves `spool/` too.*
*Corrected 2026-12-25: the uploader is written, `bin/adsb-uploader`, and landed for the 🏠 stationary
first ([§8](#8-build-order) step 4). `setup/steps/45-uploader.sh` refuses the 🎒 portable until its
at-home and metered-link guards are built, so on this rig the pull is still how the data comes off.
Nothing writes the spool still: the uploader takes closed files under `beast/`, never `spool/`. The
line above read "uploader (yours to write)" until today.*

⛔ **The portable uploader does not upload in the field.** [§2](#2-two-rigs-not-one) means it
literally: there is no network out there. It writes numbered batches to `spool_dir` for the whole
session and ships them the next time the rig sees a network. ➡️ Which is why rule 3 below is not
optional on this rig, and why `uploader.endpoint` may be null — a rig that only ever logs locally
is a valid rig.

*Corrected 2026-10-10: struck "and `uploader.endpoint` stays null" above. Both rigs get an
automatic uploader (the aim is fewer hand steps), built and first proven on
the 🎒 portable at home ([§8](#8-build-order) step 4). Until it lands, the pull is how the data
comes off, and `uploader.endpoint` is null. For the two rigs here a null endpoint is therefore
interim. Whether it stays a valid setting once the uploader exists, as the paragraph above says, is
for the uploader's design and is not decided.*

ℹ️ **The wifi in the [§5](#5-power-portable-only) power budget is a local link, not a route out.**
A phone hotspot or the Pi's own AP, so you can check a headless rig is alive without carrying a
screen. ⛔ Nothing in the software should assume it reaches the internet.

**🏠 Stationary — everything serves the archive:**

```
  readsb  (or dump1090-fa)   → decodes 1090 MHz
  chrony (plain NTP)         → ⛔ no gpsd, no RTC. Position is a constant in config
  tar1090                    → local web map; it also earns its keep aiming the mast
  dump978-fa (step 12)       → 978 MHz on a second dongle, only if dongles.uat is set (§3d)
  dumpvdl2 (later option)    → ACARS/VDL2 on a dongle of its own (RADIOS.md)
  feeder client              → whatever aggregators you feed (§9)
  archive writer (step 40)   → BEAST to the archive drive, retention enforced in the writer (§9)
  extractor (workstation)    → pulls a time window back out of the archive (§9)
```

*Corrected 2026-10-10: the writer and the extractor are written. `bin/adsb-writer` is installed by
`setup/steps/40-archive-writer.sh`, ~~which is 🎒 portable-only until the 🏠 stationary's archive SSD
question is decided, so nothing
installs it on this rig yet~~. `tools/adsb-extract` runs on a workstation, on pulled files.*
*Corrected 2026-12-23: step 40 has run on both rigs since 2026-11-22 ([§8](#8-build-order)).*
*Added 2026-12-25: with `dongles.uat` set, step 42 also records `dump978-fa`'s output to the archive drive,
in `uat-air/` and `uat-ground/`. ~~Not yet run on a rig.~~ Running on a home stationary since the same day.*

📋 **~~The uploader, the archive writer and the extractor do not exist here yet.~~** *Corrected
2026-10-10: ~~the uploader does not exist here yet;~~ the archive writer and the extractor do (above).*
*Corrected 2026-12-25: so does the uploader, on the 🏠 stationary only (above).*
Four rules worth following when you write ~~the first two~~ — the first three apply to any logger, the fourth is
specific to a rig with no network:

1. ⛔ Store **every candidate**, never a pick. Narrowing at write time throws away the evidence
   you need to check the pick later.
2. ⛔ Record a **failed read as a sample carrying an error**. A gap and an empty sky are different
   facts, and a schema that cannot tell them apart will silently conflate them.
3. ⛔ Buffer to disk **before** uploading, and number batches so a retry is idempotent.
4. ⚠️ **Refuse to record until the clock is disciplined** — by GPS on the portable rig, by NTP on
   the stationary one. An un-disciplined Pi clock silently corrupts every correlation made from
   that session, and it is cheap to check (`chronyc tracking`) before you start.

*Corrected 2026-10-10: struck "the first two" above. They were the first two of the three the
struck sentence before them named: the uploader and the archive writer. The archive writer,
`bin/adsb-writer`, is written (above); whether it follows these rules is not checked here. The
rules apply to the uploader~~, still to be written~~.*
*Corrected 2026-12-25: the uploader, `bin/adsb-uploader`, is written too; whether it follows these
rules is not checked here.*

---

## 8. Build order

➡️ **Build the 🎒 portable rig first.** The stationary rig reuses everything you learn, and steps
0–1 are identical for both.

*Added 2026-10-10, updated 2026-10-11: **the 🎒 portable is completed first**. "Completed"
means the stale-sweep fixes; where the collected data lives; the interface, which is the field
display showing the rig's position and the time for the camera shot, and a viewer; the 🎒
pre-field checklist; and a field session. ATC playback does not gate it: it comes after the 🏠
stationary. Whether the viewer gates completion is not
settled. The interface comes before the 🏠 stationary's design
(the aim is the remote rig done sooner). The uploader is not part of
"completed". There are two 🏠 stationary rigs, the home one first; the uploader comes before the
🏠 remote stationary's deploy, and the 🏠 home stationary may be built before it (step 4 below).
The second radio comes
after the stationary (step 5 below). ➡️ Where steps 4–6 below differ from this, this holds.*

**The software is one command.** *Added 2026-10-04.* ~~⚠️ Built, and not yet run on a Pi.~~
*Corrected 2026-10-05: it ran on the portable Pi on 2026-10-04 and again on
2026-10-05, which completed the build at `e019b29` with a reboot.* Once
Raspberry Pi OS is installed, run this on the Pi. Missing hardware does not stop it: ~~the update
timer it installs finishes the build once the hardware is there.~~ *corrected 2026-10-10: the update
timer it installs finishes the build once the hardware is there only while no writer is recording;
on a recording 🎒 portable a ~~pull window~~ *maintenance window (renamed 2026-11-22)* finishes
it (the reboot bullet below).*

```
curl -fsSL https://raw.githubusercontent.com/Wezdenko-L-L-C/adsb-receiver/stable/setup/bootstrap.sh \
  | sudo bash -s -- --role portable
```

*Changed 2026-10-05 (`94e4f94`): this line and the clone below took `main` until then. Both rigs
now follow `stable`, the branch CI advances only when it is green, so the script
comes from the branch it builds. ⚠️ Before `stable` exists, the `curl` returns 404 and nothing
runs.*

⚠️ *Added 2026-10-10: `stable` advances only once CI is green, about three minutes after a push, so
the one command run within those minutes builds the previous green commit. It prints the commit it
builds (`==> stable is <sha12>`). The checkout form below builds the checkout's `HEAD` instead, and
warns if that is not on `stable` yet (CI may still be running).*

To read what runs before it runs, clone the repo and run the bootstrap from your checkout. It then
builds the commit you read, not a newer one:

```
sudo apt install -y git
git clone --branch stable https://github.com/Wezdenko-L-L-C/adsb-receiver.git
sudo bash adsb-receiver/setup/bootstrap.sh --role portable
```

`--role stationary` needs the rig's surveyed position, as `--set position.latitude=…` and the
like, or a whole file with `--config FILE`. `--no-format` and `--no-reboot` turn off the two acts
below.
⚠️ **Starting it is your agreement. It does these without asking:**

- **It formats the archive drive,** on either role (on the portable only until 2026-11-22), and only
  under a strict rule: if a drive is already labeled for the archive, nothing is formatted;
  otherwise exactly one unmounted, removable USB disk of at least 8 GB, with no filesystem on it,
  or one that a read-only mount proves empty. Anything else, it refuses, carries on without the
  drive, and shows the command to run by hand in the login banner. Only this first run formats: a drive plugged in later is
  formatted by hand.
- **It writes the RTC overlay** into `config.txt`, on the portable only, unless the RTC is already
  wired into boot.
- **It reboots once,** after a 5 s notice, on a first build, when those changes need it. ~~After the
  boot the update timer finishes anything still incomplete, such as a step waiting for hardware
  that was plugged in late.~~ *Corrected 2026-10-10: the update timer finishes an incomplete build
  only while nothing holds the recording lock. On a recording 🎒 portable the writer holds it from
  every boot, so every timer run skips and changes nothing. There the build is finished by the next
  ~~pull window~~ *maintenance window (renamed 2026-11-22)*, which runs the same update: ~~`tools/pull-archive` from your workstation~~
  *`tools/pull-archive --end-session` from your workstation (corrected 2026-11-11: a pull without
  it is live, opens no window and runs no update)*; `sudo
  systemctl start adsb-pull-window.service`, then `stop`, on the rig *(from 2026-11-22
  `adsb-maintenance-window.service`; the old name still works on the portable until round 2 of the
  rename)*; or the home opener,
  `adsb-home-update`, which opens the window by itself at home once `update.home_ssid` is set in
  `station.yml` (the template leaves it empty, and empty means off).*

ℹ️ *Added 2026-10-10:* **It also makes the journal persistent,** on both rigs, by the shared step
`setup/steps/06-journal.sh`. It installs `/etc/systemd/journald.conf.d/60-adsb-receiver-persistent.conf`,
`Storage=persistent` capped at `SystemMaxUse=200M`, which outranks Raspberry Pi OS's own
`Storage=volatile` drop-in, so the logs of a boot are still there after the next one. It restarts
journald, and flushes the journal to `/var/log/journal`, only when it runs under the updater, as
the one command and the update timer run it: the updater holds the recording lock, and a restart
on a recording rig could drop the writer's log stream. Run by hand, it installs the drop-in and
warns, and journald loads it at the next boot.

ℹ️ *Added 2026-10-10: the order for a first build, with the one command.*

- Install Raspberry Pi OS.
- Fit what the steps check before you run it: the RTL-SDR stick; and on the 🎒 portable, the GPS
  puck, the RTC (after its charge-path fix, [§6b](#6b-gps-alone-does-not-close-it)), and the
  archive drive, in a black USB 2 port. Only the first run formats the
  drive (above), and a step whose hardware is missing leaves the build incomplete until a later run
  finds it.
- Run the one command. Its `00-drivers` is step 0's driver install (step 0 below): the packaged
  driver, not [§4](#4-drivers-first)'s from-source build.
- After its reboot, the checks below: step 0's tuner check, and the ones under the sky.

ℹ️ *Added 2026-10-10: the step scripts the one command runs, from `setup/steps/`. `update.sh` runs
them in filename order, and on a first build runs `50-updater` first. A 🎒 step asserts the portable role, and
on the other rig `update.sh` skips it.*

- `00-drivers`: the packaged RTL-SDR driver and the DVB blacklist. Step 0 below.
- `05-config`: `station.yml` into `/etc`, the `adsb-receiver` user, the `adsb-operator` group, and
  the recording lock's `tmpfiles.d` entry.
- `06-journal`: the persistent journal (above).
- `10-decoder`: `readsb`, built from source at a pinned commit with RTL-SDR support, against the
  packaged `librtlsdr` 2.0.2, and never installed from apt; and `tar1090`, installed by its own
  installer from a pinned commit. ⚠️ Its aircraft database, `tar1090-db`, is not pinned. Step 1.
- `12-uat-decoder`: 978 UAT on the map, on a rig whose `station.yml` gives the 978 stick's serial in
  `dongles.uat`: `dump978-fa` and `skyaware978`, built from source at a pinned commit, and `tar1090`'s
  two 978 keys. With the key null or absent it installs nothing. *Added 2026-12-25; ~~not yet run on a
  rig~~ running on a Pi 5 since the same day.*
- `14-feed-adsblol`: feeds adsb.lol from a second, radio-less `readsb`, on a rig whose `station.yml`
  sets `feeders.adsblol.enabled: true` ([§9](#9--the-archive-and-feeding)). Off by default on both rigs,
  and then it installs nothing. *Added 2026-12-25; ~~not yet run on a rig~~ feeding from a home
  stationary since the same day, 1090 only.*
- `15-stationary-position` 🏠: `bin/adsb-position`, a socket-activated responder that serves
  `station.yml`'s position to readsb on `127.0.0.1:2947` in gpsd's protocol. *Added 2026-11-22;
  step 4b below.*
- `20-portable-clock` 🎒: `gpsd`, `chrony`, the RTC and `bin/clock-preflight`. Step 2.
- `20-stationary-clock` 🏠: `chrony` on NTP only, `bin/clock-preflight`, and on Wi-Fi the burst
  timer. *Added 2026-11-22.*
- `30-archive-drive`: mounts the archive drive (a USB drive, or an NVMe partition) and installs `bin/archive-preflight`; after the
  clock step and before the writer. It never formats. *Both rigs since 2026-11-22 (was 🎒).* *Added
  2026-12-25; ~~not yet run on a rig~~ on both home rigs since the same day, where no repair has been seen:* it gives the drive's top folder to root, with read and enter alone for
  everyone else, and so does `archive-preflight` at each run.
- `40-archive-writer`: `bin/adsb-writer` and its unit. *Both rigs since 2026-11-22 (was 🎒).*
- `42-uat-writer`: records 978 UAT, on a rig whose `station.yml` gives the 978 stick's serial in
  `dongles.uat`: two more instances of `bin/adsb-writer`, into `uat-air/` and `uat-ground/` beside `beast/`.
  With the key null or absent it installs nothing, except on a rig that has recorded 978 before: there it
  installs a 10-minute job that deletes the leftover 978 files, oldest first, when the drive runs low.
  *Added 2026-12-25; ~~not yet run on a rig~~ run on both home rigs the same day, and recording on
  a home stationary. The 10-minute job has not been seen on a rig.*
- `45-uploader` 🏠: `bin/adsb-uploader` and its 10-minute timer, which copy closed files to the
  store, check each, and delete the local copy. Off until `uploader.enabled` is true. *Added
  2026-11-22; step 4b below.*
- `50-updater`: the updater, its timer and the login banner.
- `55-security`: `unattended-upgrades`, switched off on its own schedule, and the apt configuration the
  updater runs it with: Debian's security updates, and four packages from the Raspberry Pi archive
  (`openssl`, `libssl3t64`, `openssl-provider-legacy`, `wpasupplicant`); never the kernel, firmware,
  EEPROM or Tailscale, and no automatic reboot. Both rigs. *Added to this list 2026-12-25.*
- `58-maintenance-window`: the maintenance window, `adsb-maintenance-window.service`, which stops
  the writer while an update runs; its cap is 2 h on the 🎒 portable and 50 min on the 🏠
  stationary. *Added 2026-11-22.*
- `60-portable-pull` 🎒: ~~the pull window~~ *the maintenance window's old unit,
  `adsb-pull-window.service`, kept in round 1 of the rename (2026-11-22),* that ~~`tools/pull-archive`~~ *`tools/pull-archive
  --end-session` (corrected 2026-11-11: a default pull opens none)* opens, and the sudoers rule that
  lets it *(under both names since 2026-11-22)*.
- `70-window-opener`: the window opener, `adsb-home-update`. On the 🎒 portable it is home-gated,
  off until `update.home_ssid` is set; on the 🏠 stationary it runs nightly at 04:30 and opens a
  window only when `adsb-update --check` reports an update pending that the updater's gate would let it run. *Was
  `70-portable-home-update` 🎒 until 2026-11-22.*
- `75-stationary-health` 🏠: the health sender, `bin/adsb-health`, and its 5-minute timer, which post
  alerts to Discord and a heartbeat to healthchecks.io. You paste the two URLs by hand into
  `/etc/adsb-receiver/health.secrets`. *Added 2026-12-25; on the home rigs since 2026-12-23. With
  `dongles.uat` set it also has two 978 alerts, ~~not yet run on a rig~~ both seen to open and close on
  a home stationary the same day.*
- `80-portable-slate` 🎒: the field display, `bin/adsb-slate`, which draws the camera slate on
  tty1, the HDMI console, in place of tty1's login prompt.

*Steps 3 to 6 below have no script. ~~The 🏠 stationary's clock step, `20-stationary-clock`, is not
written.~~* *Corrected 2026-11-22: it is, with `45-uploader`; step 4b below is the hand part.*

ℹ️ ~~`10-decoder`, the step that installs `readsb` and `tar1090`, is not in the repo yet, so until it is, the command does
not give you step 1's map.~~ *Corrected 2026-10-05: `10-decoder`, the step that installs `readsb`
and `tar1090`, is in the repo (`42b5115`) and ran on the portable Pi on 2026-10-05.*

✅ **After the build, these stay yours to check, under the sky.** The build does not wait for them,
and no script can pass them for you:

- [ ] `tar1090` shows aircraft (step 1).
- [ ] `gpsd` has a fix, and `chronyc sources` shows GPS disciplining the clock (step 2).
- [ ] The Pi still knows the time after a power cycle **with the network unplugged** (step 2).

0. ⛔ ~~**Install the drivers first** ([§4](#4-drivers-first)) and confirm~~ *Corrected 2026-10-10:
   with the one command, its `00-drivers` installs the drivers, the packaged driver and not
   [§4](#4-drivers-first)'s from-source build, and this check comes after its reboot ("the order
   for a first build", above, and the hazard below). Confirm* `rtl_test -t` ~~names an
   **R828D**~~ *opens the stick and names its tuner*. Every step below would otherwise be debugging the wrong thing.
   *Corrected 2026-10-04: an R828D is only what a V4 reports. ~~The step script `00-drivers` fails an
   R828D without its V4 line, and passes any other tuner with a warning.~~ The stick first used here was a counterfeit V4 with an R820T2, and the replacement radio is an
   RTL-SDR Blog V3 (R820T2), not yet in hand on 2026-10-04.*
   *Corrected 2026-10-05: `00-drivers` no longer checks the tuner, and no step's verify opens the
   stick. The tuner check is `10-decoder`'s, read from `readsb`'s own open of the stick, and it only
   warns: an R828D without its V4 line, a V4 line on another tuner, and Blog or V4 in the EEPROM on
   another tuner each print a warning, and the step passes once the stick is streaming.*
   ℹ️ *Added 2026-10-05: with the one command above, step 0 is `setup/steps/00-drivers.sh`, which
   installs the packaged driver from apt and blacklists the kernel's DVB driver. It does not do
   [§4](#4-drivers-first)'s from-source build. ~~This step's order is not yet rewritten for the one
   command.~~* *Corrected 2026-10-10: the order with the one command is above, under "the order for
   a first build". ~~This step's own first line is not rewritten.~~* *Corrected 2026-10-10, later:
   it now carries a correction.*
   ⚠️ *Added 2026-10-05: on a first build, before its reboot, the kernel's DVB driver is still
   loaded, and every close of the stick hands it back to that driver, which re-probes it. That is
   the hazard behind the 2026-10-04 hub drop. The `rtl_test -t` check above
   stands as a hand check, because the rule that no step opens the stick covers verifies, not
   you. After the reboot, `journalctl -u readsb -b` shows the same tuner line without opening the
   stick.*
1. Build it **on the bench**, on wall power and wifi. Confirm `tar1090` shows aircraft.
2. Add GPS and the RTC. Confirm `gpsd` has a fix, `chronyc sources` shows GPS disciplining the
   clock, and the Pi still knows the time after a power cycle **with the network unplugged**.
   ⛔ *Added 2026-10-04:* **fix the RTC board's charge path before you wire it to the Pi**
   ([§6b](#6b-gps-alone-does-not-close-it)). It is an assembly check: the board charges its cell
   from the moment it is powered, and no script can see it.
   ℹ️ *Added 2026-10-10: with the one command, this step's script is
   `setup/steps/20-portable-clock.sh`. Its verify checks only the install tier: `gpsd` has the puck
   open and NMEA arrives, `chrony` lists the GPS refclock, the RTC reads a time,
   `systemd-timesyncd` is masked (or absent) and inactive, and `bin/clock-preflight` runs,
   passing whether or not it finds the clock ready. It never judges the sky, so the three checks
   above stay yours, under the sky.*
3. Only then take it out on battery — that is where undervoltage and antenna placement problems
   appear, and you want everything else already known-good.
   📋 *Added 2026-10-10: 🎒 the archive's pre-field checklist (among its items: power cuts
   mid-recording, a boot with the drive pulled, a full pull, an update inside the pull window) is to be run before taking the rig out.*
   *Update 2026-11-11: "a full pull" there is now a pull with `--end-session`, and the list gains
   the checks for the first live pulls.*
4. Write the uploader ~~last~~, against a receiver you already trust.
   *Corrected 2026-10-10, and again 2026-10-11: not last. The uploader comes before the 🏠 remote
   stationary's deploy; the 🏠 home stationary may be built before it. It is not part of
   the 🎒 portable's completion (above). Every rig gets it ([§7](#7-software)): it is built and first proven on the 🎒 portable at home, where a hand can
   reach the drive, then inherited by the stationaries. Its receiving end is a private service
   outside this repo, as planned 2026-10-04. ➡️ The 🏠 remote stationary's deploy waits on that
   service's hosting being built, because the gate of 2026-10-04 stands: automatic upload works
   before any remote station deploys. ⚠️ Until the change that lands the uploader, the 🏠
   stationary still has no `uploader:` block: its template leaves one out on purpose, and the
   planned `20-stationary-clock` is to refuse one. Both stand until then.*
   *Update 2026-11-22: the uploader landed for the 🏠 stationary first, not the 🎒 portable, to a
   Google Drive shared drive, the store the pull already fills. The
   stationary now has an `uploader:` block, and `20-stationary-clock` refuses none.*

   **4b. 🏠 The uploader's credential, and a stand-in stationary's first build.** *Added
   2026-11-22.* ⏱️ **Your hands-on time: about 45–55 minutes once**, verification included; then
   none per upload. Unattended waiting (the build) is not counted.
   *Added 2026-12-23: B and C describe the stand-in, a Pi 4 on Wi-Fi with a USB archive drive. The
   🏠 home stationary is now a Pi 5 on Ethernet that boots from NVMe, its archive a partition labeled
   `adsb-archive` on the same drive ([§3c](#3c--stationary-additions)). There, make that partition
   when you image the drive (~~this file has no procedure for it~~ step 4c below, added 2026-12-25),
   plug in no USB drive, and leave out
   `--set archive.min_free_gb=4`.*

   | Part | Your time |
   | --- | --- |
   | A. The service account and its key | 15–20 min |
   | B. Pi OS on the card, Tailscale | 20–25 min |
   | C. The key onto the rig, the one command | about 5 min |
   | D. Checking the first upload | about 5 min |

   *A. Once, in a browser (console.cloud.google.com, signed in to the Workspace account that owns
   the store):*
   1. Pick or create a project. APIs & Services → enable the **Google Drive API**.
   2. IAM & Admin → Service accounts → create one (a name such as `adsb-uploader`; no roles).
   3. Its Keys tab → Add key → JSON. The file downloads. ⚠️ If the console refuses with "Service
      account key creation is disabled", the organization policy
      `iam.disableServiceAccountKeyCreation` is on, which Google enforces by default on
      organizations created since 2024 (belief, not checked for this one): an Organization Policy
      Administrator turns it off for this project only, then step 3 again.
   4. In Drive, the store's shared drive → Manage members → add the service account's email (its
      `client_email`, ending `.iam.gserviceaccount.com`) as ~~**Content manager**~~
      **Contributor**. Nothing else is shared with it.
      *Corrected 2026-11-22: Contributor, not Content manager. The uploader never
      deletes or moves anything in the store, and a Contributor cannot trash, so a compromised rig
      cannot empty the shared drive.* ⚠️ Not yet verified that Contributor is enough for rclone
      with a service account: if the first upload (D below) fails on permissions, raise the
      member to Content manager.

   *B. The card and the network:* Raspberry Pi Imager, Pi OS Lite 64-bit, with the hostname set (it
   becomes the store's folder for this rig: choose it once, never rename it), the home
   Wi-Fi, and your SSH key. Boot, then install Tailscale by hand and tag it `tag:rig`, as on the 🎒
   portable.

   *C. The key, then the one command:* copy the key to the rig and install it root-only **before**
   the build, so step 45 finds it:

   ```
   scp ~/Downloads/<key>.json pi@<host>:/tmp/sa.json
   ssh pi@<host> 'sudo install -D -m 0600 -o root -g root /tmp/sa.json /etc/adsb-receiver/uploader-sa.json && shred -u /tmp/sa.json'
   ```

   Then the one command, with `--role stationary`, the surveyed position, a USB drive plugged in
   (the bootstrap formats it when it is the only empty one, as on the portable), and the uploader:

   ⚠️ **Plug a USB archive drive into a black USB 2 port on the Pi 4**, not a blue USB 3 one. Step 30's
   verify demands a 480 Mb/s USB 2 link of a USB drive, on both rigs, and fails on a USB 3 port. The radio stick can
   go in the other black USB 2 port or a blue one.

   ```
   curl -fsSL https://raw.githubusercontent.com/Wezdenko-L-L-C/adsb-receiver/stable/setup/bootstrap.sh \
     | sudo bash -s -- --role stationary \
         --set position.latitude=<lat> --set position.longitude=<lon> --set position.altitude_m=<m> \
         --set archive.min_free_gb=4 \
         --set uploader.enabled=true --set uploader.shared_drive_id=<the shared drive's ID>
   ```

   `archive.min_free_gb=4` suits a small USB drive (the template's 20 is for the Pi 5's NVMe).

   *Added 2026-11-22:* the surveyed position reaches readsb through step `15-stationary-position`
   (a static responder on `127.0.0.1:2947`; no gpsd, no `--lat`/`--lon`). Latitude and
   longitude are required: without them the step fails and the rig is not ready. Its `--verify`
   checks that readsb's `receiver.json` matches `station.yml` within 1 m, and never prints the position.

   *D. The check:* about 20 minutes after the build, the store shows `<host>/beast/<today>/` with
   files, and on the rig `sudo cat /var/lib/adsb-uploader/state.json` says `"result": "ok"`.
   `journalctl -u adsb-uploader -n 50` has each run.

   ⚠️ *Why not automated further:* A and B are one-time console and imaging steps; A could be four
   `gcloud` commands (create the service account, enable the API, create the key), saving about 10
   minutes, but it needs `gcloud` installed and signed in on your machine, and the shared drive's
   membership is still a Drive setting. D can be done for you through the Drive connector, which
   leaves you the `state.json` look. ⚠️ *Not automatic yet:* updates on a recording stationary.

   **4c. 🏠 Imaging the NVMe drive (Pi 5).** *Added 2026-12-25.* ⏱️ **Your hands-on time: about 30
   minutes, once** (an estimate, not timed). You boot the Pi from an SD card and write the NVMe drive
   from there. At the end, partition 1 is the boot partition, partition 2 is the root, up to 64 GiB,
   and partition 3 is ext4, labeled `adsb-archive`, over the rest. Step 30 mounts partition 3: ⛔ do not
   add it to `/etc/fstab`. ⚠️ A drive over 2 TiB does not fit the image's MBR partition table.

   ⚠️ *What has been tried:* on 2026-12-25 the image, its checksum, and the partition and filesystem
   commands of steps 3 and 4 were run on a 256 GB image file (a 63.5 GiB root, a 174 GiB archive, a
   clean `e2fsck`), and step 5's `sed`, `printf` and `grep` lines on sample files. Since 2026-12-23 a
   Pi 5 in a Pironman 5 case has run from an NVMe drive with this layout, these boot-file changes and
   this boot order, its SD card left in, but it was not made by typing these commands. Nobody has yet
   typed them from start to finish on a Pi.

   *1. The SD card.* With Raspberry Pi Imager 2.x, write Raspberry Pi OS Lite 64-bit, with the user,
   password, SSH key, Wi-Fi country and hostname set. (Imager 1.x cannot customize trixie images, by
   Raspberry Pi's documentation.) Fit the NVMe drive, boot the Pi from the card, and log in over SSH.

   *2. Find the drive, and check that you are on the SD card:*

   ```
   findmnt -no SOURCE /        # must start /dev/mmcblk
   lsblk -o NAME,SIZE,MODEL,SERIAL,PTUUID,MOUNTPOINTS
   ```

   The commands below assume that the NVMe drive is `/dev/nvme0n1`, that it is the only one, and that
   nothing on it is mounted. If it is not listed, an adapter that is not a HAT+ may need
   `dtparam=pciex1` in `/boot/firmware/config.txt` and a reboot (documented). If yours did, the same
   line goes in the new drive's `config.txt` too, which is `/mnt/config.txt` during step 5 (inferred,
   not tried).

   *3. Download the image, check it, and write it.* ⛔ **`wipefs` and `dd` ERASE the whole NVMe drive.**
   Go on past the `sha256sum` line only if it says `OK`.

   ```
   cd /var/tmp
   curl -fLO https://downloads.raspberrypi.com/raspios_lite_arm64/images/raspios_lite_arm64-2026-12-22/2026-12-22-raspios-trixie-arm64-lite.img.xz
   echo "3b8aa46f9bbac4bbcf38aeda827e2856c610b293deb283e71a9ed07bcaf592dc  2026-12-22-raspios-trixie-arm64-lite.img.xz" | sha256sum -c
   sudo wipefs --all /dev/nvme0n1
   xz -dc 2026-12-22-raspios-trixie-arm64-lite.img.xz | sudo dd of=/dev/nvme0n1 bs=4M iflag=fullblock conv=fsync status=progress
   sudo partprobe /dev/nvme0n1
   ```

   A newer image has its own checksum, on Raspberry Pi's download page. These steps were checked
   against this one.

   *4. The partitions:*

   ```
   sudo parted -s /dev/nvme0n1 resizepart 2 64GiB
   sudo udevadm settle
   sudo e2fsck -f -p /dev/nvme0n1p2
   sudo resize2fs /dev/nvme0n1p2
   sudo parted -s /dev/nvme0n1 mkpart primary ext4 64GiB 100%
   sudo udevadm settle
   sudo wipefs --all /dev/nvme0n1p3
   sudo mkfs.ext4 -L adsb-archive -m 0 /dev/nvme0n1p3
   sudo tune2fs -c 1 /dev/nvme0n1p3
   ```

   `tune2fs -c 1` asks for an fsck on every mount. Step 30's mount unit runs that check before it
   mounts the archive, and its verify fails if the count is not 1.

   *5. Before the first boot, copy the login, and stop the root growing over partition 3.*
   `my-station` stands for the name you choose: it becomes the store's folder for this rig, as B in
   4b says.

   ```
   sudo mount /dev/nvme0n1p1 /mnt
   sudo cp /boot/firmware/{user-data,meta-data,network-config} /mnt/
   sudo sed -i 's/^hostname:.*/hostname: my-station/' /mnt/user-data
   printf '\ngrowpart: {mode: "off"}\nresize_rootfs: false\n' | sudo tee -a /mnt/user-data >/dev/null
   words=$(grep -oE '(cfg80211[.]ieee80211_regdom|ds)=[^ ]+' /boot/firmware/cmdline.txt | tr '\n' ' ')
   sudo sed -i -e 's/ resize$//' -e "s/\$/ ${words% }/" /mnt/cmdline.txt
   cat /mnt/cmdline.txt
   sudo umount /mnt
   ```

   What `cat` prints must be one line, without the word `resize`, and with the `ds=nocloud;i=…`
   word from the SD card. With `resize` left in, the first boot grows partition 2 and gives the disk a new id. ⚠️
   `user-data` holds a password hash: do not post it.
   Then run step 2's `lsblk` again and compare the `PTUUID` column: the NVMe drive's must differ from
   the SD card's. It does once the SD card has done its own first boot (inferred). ⛔ If the two are
   equal, stop.

   *6. The boot order, last.* Run `sudo rpi-eeprom-config --edit`, set `BOOT_ORDER=0xf416`, and keep
   the other lines. It reads from right to left: NVMe, SD card, USB, repeat. The documented
   alternative is `raspi-config`, Advanced Options, Boot Order. An adapter that is not a HAT+ may also
   need `PCIE_PROBE=1` there, in the `rpi-eeprom-config` file (documented). Then `sudo reboot`.

   *7. The check.* `findmnt /` must show `/dev/nvme0n1p2`, and `lsblk -o NAME,SIZE,LABEL` a root of
   about 63.5G and `adsb-archive` over the rest. If `findmnt` shows `mmcblk`, the Pi booted the SD
   card. Leave the SD card in until this has worked: it is the way back. The new system has new SSH
   host keys, so SSH warns if you reuse the SD card's name or address.
   Then the one command, as C in 4b has it, with the changes 4b's 2026-12-23 note gives for an NVMe
   rig: no USB drive, and no `--set archive.min_free_gb=4`.
5. ⭐ **Add a second radio only after all of the above is boring.** Adding dongles is exactly what
   destabilizes a working rig — see [RADIOS.md](RADIOS.md). ➡️ Order its parts at this point, not
   with the first order: [§3d](#3d--the-second-radio--either-rig).
   *Corrected 2026-10-10: the second radio comes after the 🏠 stationary (step 6), not before it
   (the order at the head of this section). It still goes on only once the
   rig is boring.*
6. 🏠 **Then build the stationary rigs, the 🏠 home one first**, reusing steps 1 ~~and 5~~ — but
   ⛔ **not** step 2. Their own extra step is the mast, because height is the only thing that
   materially changes reception.
   *Corrected 2026-10-10, and again 2026-10-11: struck "and 5": step 5 now comes after this one, so
   the stationaries are built before any second radio. The uploader (step 4) comes before the 🏠
   remote stationary, not before the 🏠 home one.*
   📋 *Added 2026-10-10, updated 2026-10-11: before the 🏠 remote stationary moves to its site, run a pre-ship checklist
   (a sky check with the real collinear, cold power cuts, a smart-plug power cycle, the WAN unplugged, an update that rolls back, a
   retention fill, Tailscale key expiry disabled, the heartbeat and an alert received).*

⚠️ **Receiving ADS-B is legal in the US**; this is a receive-only device and transmits nothing.
⛔ **That blanket statement stops being true once an airband dongle is attached**, and receive-only
is not the whole test abroad. See the jurisdiction table in
[RADIOS.md §3](RADIOS.md#3-atc-audio--rtl_airband-portable) before travelling.

---

## 9. 🏠 The archive, and feeding

⛔ **~~This is the stationary rig's job, and it is why that rig exists.~~** Feeder tiers want high
monthly uptime and an archive wants no holes — neither of which a receiver that leaves the house
can deliver.
*Corrected 2026-10-10: the archive is no longer the 🏠 stationary rig's alone. Both rigs archive
everything, for matching to photographs by UTC time; the 🎒 portable records onto its own
archive drive ([§7](#7-software)).*

**Feeding costs nothing extra.** The decoder is already running. Aggregators generally reward
feeders with better API allowances than registered non-feeders, and the specific benefit worth
having is usually *your own receiver's* state vectors, uncharged and unthrottled.

⚠️ **An API allowance is not a recording budget.** A day holds 86,400 seconds; even a generous
feeder tier answers occasional questions rather than streaming. And feeding generally does **not**
unlock deep historical backfill, which tends to stay restricted to research and government use.

⭐ **So the archive, not the API, is what gives you history** — and it is better than any API tier,
because it is yours: no credits, no rate limit, no egress block, nobody else deciding what you may
keep. Budget roughly **~200 MB/day compressed** for a busy US metro at 1 Hz, or ~73 GB/year.

**Three things to settle before writing it:**

1. ⛔ **Retention policy, enforced in the writer.** An unbounded archive fills the disk and then
   *silently stops recording*. Put the limit in the writer, not in a cron job somebody forgets.
2. ⚠️ **Use an existing format.** `readsb` already emits BEAST and the archiving problem is solved
   upstream. A bespoke JSON archive is a format only you can read, for no gain.
3. ⭐ **An archive is worth only what the extractor gets out of it.** The value is not in keeping
   the bytes; it is in pulling a time window back out. Build the extractor alongside the writer, or
   the archive is just a disk filling up hopefully.

ℹ️ **Feed anyway.** It earns allowance for occasional lookups, and it is the rent for a public good
this kind of project leans on.

**adsb.lol is the feed that is built** (`setup/steps/14-feed-adsblol.sh`, added 2026-12-25). A
second, radio-less `readsb` reads the rig's own BEAST on `127.0.0.1:30005` and sends it, reduced,
to `feed.adsb.lol:30004` under the rig's UUID (`/etc/adsb-receiver/adsblol-uuid`, made when
the feed is first turned on, and kept). Its feed client (github.com/adsblol/feed, read 2026-11-25) asks for no
account or key. The rig's position is not sent, but adsb.lol, or anyone on the path, may be able to
estimate it: reception times and signal levels go out unencrypted. There is no MLAT: adsb.lol's MLAT client takes the exact
antenna position, which it sends to adsb.lol, and wants a receiver that stays put.

**978 aircraft are sent too, where `dongles.uat` is set** to a usable serial (added 2026-12-25). The
same feed process then also reads `dump978-fa` on `127.0.0.1:30978`; there is no separate switch.
After setting or clearing `dongles.uat`, run steps 12 and 14 again. With the 978 stick out or its
decoder down, the 1090 feed goes on. ⚠️ 978 in the feed is not yet run on a rig.

- **Off by default, on both rigs** (ruled 2026-12-25). To feed, set `feeders.adsblol.enabled: true` in
  `/etc/adsb-receiver/station.yml` and run `sudo setup/steps/14-feed-adsblol.sh`. ⚠️ On the 🎒 portable
  the link may be a metered hotspot.
- **To stop:** set it to `false` and run the step again. It stops and removes the feed's unit and keeps
  the UUID, so the rig is the same station if the feed is turned on again.
- **A problem with the feed is a warning, and the update still goes through** (ruled 2026-12-25). If
  the feed's unit does not enable, start, stay active or connect to the rig's own `readsb`, the step
  warns and passes. A setting it cannot use (`enabled: "no"` in quotes, `feeders: true`) gets a
  warning and counts as off, so a feed that was on is stopped and removed. ⚠️ So read the step's
  output for `WARNING`: a pass alone does not show that the feed runs.
- ✅ **To confirm:** `sudo setup/steps/14-feed-adsblol.sh --verify` prints whether the connection
  to port 30004 is up, and with `dongles.uat` set, the one to port 30978. adsb.lol's own view: its docs (adsb.lol/docs/feeders-only/my-map, read
  2026-11-25) say `https://my.adsb.lol`, "accessed by your IP, redirects you to your own
  subdomain". So ask it from the rig, `curl -sI https://my.adsb.lol | grep -i '^location'`, and open
  the address it gives from anywhere. ⚠️ Belief: that redirect is not yet seen from a rig.
