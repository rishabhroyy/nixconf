#!/usr/bin/env python3
"""NZXT Smart Device V2 fan curves while Windows is off (homelab.nix: homelab-fans).

NZXT CAM runs these in Windows; this repeats its schedule from the CAM export
(2026-12-16) so the fans behave the same in homelab mode:

    08:01-21:59  "Performance": fan1, fan2 on CPU temp, fan3 on CPU or GPU
    22:00-08:00  "Night":       quiet CPU curves, fan3 off until the GPU hits
                                55 C or the CPU 75 C

fan3 follows the GPU in CAM. Here it takes whichever of CPU and GPU asks
for more: in homelab mode the CPU does most of the work (agents,
containers) while the GPU mostly idles.

Every 2 s it reads the CPU (k10temp Tctl) and the 6700 XT (amdgpu edge)
temperatures and writes the nzxt-smart2 driver's pwm1..3 (0-255; 0 stops the
fan). The LEDs aren't on that driver: CAM already leaves them off.

    python3 fans.py --gpu 0000:2f:00.0
    python3 fans.py --selftest
"""
import argparse
import glob
import signal
import sys
import time
from collections import deque
from datetime import datetime

# (temp C, duty %), linear in between, flat outside. CAM's built-in fan
# preset for Performance; Night is the custom profile, 5 C steps collapsed.
PERFORMANCE = [(35, 50), (60, 100)]
NIGHT_CPU1 = [(55, 18), (60, 27), (70, 27), (75, 50), (80, 50), (85, 100)]
NIGHT_CPU2 = [(50, 18), (55, 27), (70, 27), (75, 50), (80, 50), (85, 100)]
NIGHT_GPU3 = [(55, 0), (60, 100)]
# Ours, not CAM's: fan3 stays off at night unless the CPU is really hot
# (a Ryzen idles at 45-55 C, so CAM's 55 C step would wake it constantly).
NIGHT_CPU3 = [(75, 0), (85, 100)]
# fan -> {temperature source: (day curve, night curve)}; the highest duty wins.
FANS = {
    1: {"cpu": (PERFORMANCE, NIGHT_CPU1)},
    2: {"cpu": (PERFORMANCE, NIGHT_CPU2)},
    3: {"cpu": (PERFORMANCE, NIGHT_CPU3), "gpu": (PERFORMANCE, NIGHT_GPU3)},
}
SAFE = 60  # % when a temperature can't be read, and on exit (until CAM takes over)
# Spin-down delay: the curve follows the hottest reading of the last 30 s,
# so a temperature sitting on a step (fan3 at 55-60 C at night) doesn't
# flap the fan on and off every 2 s.
HOLD = 15  # samples of 2 s


def duty(curve, temp):
    if temp <= curve[0][0]:
        return curve[0][1]
    for (t0, d0), (t1, d1) in zip(curve, curve[1:]):
        if temp <= t1:
            return round(d0 + (d1 - d0) * (temp - t0) / (t1 - t0))
    return curve[-1][1]


def fan_duty(curves, recent, night):
    """Highest duty any of the fan's sources asks for, each at its hottest
    reading of the last 30 s. SAFE if a source can't be read right now."""
    out = 0
    for src, (day_curve, night_curve) in curves.items():
        if not recent[src] or recent[src][-1] is None:
            return SAFE
        hottest = max(t for t in recent[src] if t is not None)
        out = max(out, duty(night_curve if night else day_curve, hottest))
    return out


def is_night(now):
    """CAM: Night 22:00-08:00, Away 08:01-21:59 (the minute at 08:00 is Night)."""
    minutes = now.hour * 60 + now.minute
    return minutes >= 22 * 60 or minutes < 8 * 60 + 1


def read_temp(pattern):
    for path in glob.glob(pattern):
        try:
            with open(path) as f:
                return int(f.read()) / 1000
        except (OSError, ValueError):
            pass
    return None


def device():
    """The controller's hwmon dir, once the driver has it (it comes back from
    Windows a few seconds after the handoff)."""
    found = glob.glob("/sys/bus/hid/drivers/nzxt-smart2/*/hwmon/hwmon*")
    return found[0] if found else None


def write(dev, fan, pct):
    with open(f"{dev}/pwm{fan}", "w") as f:
        f.write(str(round(pct * 255 / 100)))


def run(gpu):
    sensors = {
        "cpu": "/sys/class/hwmon/hwmon*/temp1_input",  # narrowed to k10temp below
        "gpu": f"/sys/bus/pci/devices/{gpu}/hwmon/hwmon*/temp1_input",
    }
    k10 = [p.rsplit("/", 1)[0] for p in glob.glob("/sys/class/hwmon/hwmon*/name") if open(p).read().strip() == "k10temp"]
    sensors["cpu"] = f"{k10[0]}/temp1_input" if k10 else "/nonexistent"
    recent = {src: deque(maxlen=HOLD) for src in sensors}
    applied, dev, waiting = {}, None, False

    def stop(*_):
        if dev:
            for fan in FANS:
                try:
                    write(dev, fan, SAFE)
                except OSError:
                    pass
        sys.exit(0)

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)

    while True:
        if not dev:
            dev = device()
            if not dev:
                if not waiting:
                    print("waiting for the NZXT controller (nzxt-smart2)", flush=True)
                    waiting = True
                time.sleep(2)
                continue
            print(f"controller at {dev}", flush=True)
            waiting, applied = False, {}
        for src, path in sensors.items():
            recent[src].append(read_temp(path))
        night = is_night(datetime.now())
        try:
            for fan, curves in FANS.items():
                pct = fan_duty(curves, recent, night)
                if applied.get(fan) != pct:
                    write(dev, fan, pct)
                    now = ", ".join(f"{src} {recent[src][-1]} C" for src in curves)
                    print(f"fan{fan}: {pct}% ({'night' if night else 'day'}, {now})", flush=True)
                    applied[fan] = pct
        except OSError as e:  # unplugged, or handed to Windows mid-write
            print(f"controller gone ({e}); waiting", flush=True)
            dev = None
        time.sleep(2)


def selftest():
    assert duty(PERFORMANCE, 20) == 50 and duty(PERFORMANCE, 35) == 50
    assert duty(PERFORMANCE, 47.5) == 75 and duty(PERFORMANCE, 90) == 100
    assert duty(NIGHT_CPU1, 40) == 18 and duty(NIGHT_CPU1, 65) == 27 and duty(NIGHT_CPU1, 82.5) == 75
    assert duty(NIGHT_CPU2, 55) == 27
    assert duty(NIGHT_GPU3, 41) == 0 and duty(NIGHT_GPU3, 55) == 0 and duty(NIGHT_GPU3, 60) == 100
    r = lambda *temps: deque(temps, maxlen=HOLD)
    fan3 = FANS[3]
    assert fan_duty(fan3, {"cpu": r(50), "gpu": r(41)}, night=True) == 0       # quiet night
    assert fan_duty(fan3, {"cpu": r(80), "gpu": r(41)}, night=True) == 50      # hot CPU wakes it
    assert fan_duty(fan3, {"cpu": r(50), "gpu": r(62)}, night=True) == 100     # CAM's GPU rule
    assert fan_duty(fan3, {"cpu": r(47.5), "gpu": r(30)}, night=False) == 75   # day: hotter wins
    assert fan_duty(fan3, {"cpu": r(70, 40), "gpu": r(30)}, night=False) == 100  # holds the 30 s peak
    assert fan_duty(fan3, {"cpu": r(50), "gpu": r(None)}, night=True) == SAFE
    at = lambda h, m: datetime(2026, 12, 16, h, m)
    assert is_night(at(22, 0)) and is_night(at(2, 0)) and is_night(at(8, 0))
    assert not is_night(at(8, 1)) and not is_night(at(12, 0)) and not is_night(at(21, 59))
    print("selftest ok")


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--gpu", default="0000:2f:00.0", help="PCI address of the GPU fan3 follows")
    ap.add_argument("--selftest", action="store_true")
    args = ap.parse_args()
    selftest() if args.selftest else run(args.gpu)
