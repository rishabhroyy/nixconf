#!/usr/bin/env python3
"""NZXT Smart Device V2 fan curves while Windows is off (homelab.nix: homelab-fans).

NZXT CAM runs these in Windows; this repeats its schedule from the CAM export
(2026-12-16) so the fans behave the same in homelab mode:

    08:01-21:59  "Performance": fan1, fan2 on CPU temp, fan3 on CPU or GPU
    22:00-08:00  "Night":       quiet CPU curves, fan3 off until the GPU hits
                                55 C or the CPU 80 C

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

# (temp C, duty %), linear in between, flat outside.
#
# GPU curves are CAM's: the 6700 XT is passed through, so CAM reads its real
# temperature in Windows too. CPU curves are not: Windows is a VM with no
# CPU sensor, so CAM's CPU curves sat at their floor (50% day, 18% night),
# and that's what the fans sound like normally. On the host the 5800X's
# Tctl is real and idles at 60-70 C, where CAM's Performance curve is 100%
# (all fans flat out from 08:01, 2026-12-16). So the CPU curves keep those
# floors through a normal idle and only ramp toward the 5800X's 90 C limit.
GPU_DAY = [(35, 50), (60, 100)]  # CAM Performance preset
GPU_NIGHT = [(55, 0), (60, 100)]  # CAM Night, fan3
CPU_DAY = [(72, 50), (85, 100)]
CPU_NIGHT = [(72, 18), (80, 30), (88, 100)]
CPU_NIGHT_FAN3 = [(80, 0), (88, 100)]  # fan3 stays off at night unless really hot
# fan -> {temperature source: (day curve, night curve)}; the highest duty wins.
FANS = {
    1: {"cpu": (CPU_DAY, CPU_NIGHT)},
    2: {"cpu": (CPU_DAY, CPU_NIGHT)},
    3: {"cpu": (CPU_DAY, CPU_NIGHT_FAN3), "gpu": (GPU_DAY, GPU_NIGHT)},
}
SAFE = 60  # % when a temperature can't be read, and on exit (until CAM takes over)
# Curves follow the average of the last 30 s: the 5800X spikes 10-15 C for
# a few seconds at a time, and following each spike (or holding its peak)
# kept the fans surging. Sustained load still gets through within 30 s.
HOLD = 15  # samples of 2 s


def duty(curve, temp):
    if temp <= curve[0][0]:
        return curve[0][1]
    for (t0, d0), (t1, d1) in zip(curve, curve[1:]):
        if temp <= t1:
            return round(d0 + (d1 - d0) * (temp - t0) / (t1 - t0))
    return curve[-1][1]


def fan_duty(curves, recent, night):
    """Highest duty any of the fan's sources asks for, each at its average
    over the last 30 s. SAFE if a source can't be read right now."""
    out = 0
    for src, (day_curve, night_curve) in curves.items():
        if not recent[src] or recent[src][-1] is None:
            return SAFE
        temps = [t for t in recent[src] if t is not None]
        out = max(out, duty(night_curve if night else day_curve, sum(temps) / len(temps)))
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
    assert duty(GPU_DAY, 20) == 50 and duty(GPU_DAY, 47.5) == 75 and duty(GPU_DAY, 90) == 100
    assert duty(GPU_NIGHT, 41) == 0 and duty(GPU_NIGHT, 60) == 100
    # The 5800X's normal idle keeps the Windows-like floors.
    assert duty(CPU_DAY, 67) == 50 and duty(CPU_NIGHT, 67) == 18 and duty(CPU_NIGHT_FAN3, 70) == 0
    assert duty(CPU_DAY, 85) == 100 and duty(CPU_NIGHT, 88) == 100 and duty(CPU_NIGHT, 76) == 24
    r = lambda *temps: deque(temps, maxlen=HOLD)
    fan3 = FANS[3]
    assert fan_duty(fan3, {"cpu": r(67), "gpu": r(36)}, night=True) == 0        # quiet night
    assert fan_duty(fan3, {"cpu": r(84), "gpu": r(36)}, night=True) == 50       # hot CPU wakes it
    assert fan_duty(fan3, {"cpu": r(67), "gpu": r(62)}, night=True) == 100      # CAM's GPU rule
    assert fan_duty(fan3, {"cpu": r(67), "gpu": r(36)}, night=False) == 52      # day idle: GPU curve, ~50%
    assert fan_duty(FANS[1], {"cpu": r(67, 67, 67, 81)}, night=True) == 18      # a spike is averaged out
    assert fan_duty(fan3, {"cpu": r(67), "gpu": r(None)}, night=True) == SAFE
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
