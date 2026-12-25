# SPDX-License-Identifier: GPL-2.0
## The arithmetic of the one-shot timer (drivers/lapic.nim).
import ../drivers/lapic

for hz in [1_000_000'u64, 24_000_000, 62_500_000, 1_000_000_000, 5_000_000_000'u64]:
  let mul = alarmMul(hz)
  doAssert mul > 0
  for ns in [1_000'u64, 10_000, 2_000_000, 10_000_000, 700_000_000]:
    let exact = float(ns) * float(hz) / 1e9
    let got = float(alarmCount(ns, mul))
    doAssert abs(got - min(exact, float(high(uint32)))) <= 1.0 + exact * 0.002, $hz & " Hz, " & $ns & " ns: " & $got
  doAssert alarmCount(0, mul) == 1, "a moment that has passed must ring at once, not switch the timer off"
  doAssert alarmCount(high(uint64), mul) == alarmCount(MaxAlarmNs, mul), "a far moment rings early, it does not wrap"
doAssert alarmMul(0) == 0 and alarmMul(999) == 0 and alarmMul(high(uint64)) == 0
echo "PASS: one-shot timer arithmetic"
