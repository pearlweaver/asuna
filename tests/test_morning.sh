#!/usr/bin/env bash
# The morning greeting's assembly and catch-up policy
# (asuna_companion.morning): the prompt Asuna writes the greeting from, the
# offline fallback, and when a delivery is due/late/done.
#
# The delivery half (notify-send, the daemon turn, the stamp file, the systemd
# timer) is device/system state and is covered by the device checklist; the
# decisions that could silently skip or duplicate a greeting are pure and are
# pinned here.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"

out=$(PYTHONPATH="$REPO/daemon" python3 - <<'PY'
from datetime import date, datetime

from asuna_companion.morning import (
    LATE_AFTER_SECONDS,
    build_greeting_prompt,
    delivery_decision,
    fallback_greeting,
    late_note,
    scheduled_for,
)

passed = 0
failed = 0


def check(label, cond, detail=""):
    global passed, failed
    if cond:
        passed += 1
        print(f"PASS\t{label}")
    else:
        failed += 1
        print(f"FAIL\t{label}\t{detail}")


day = date(2026, 12, 24)
at = lambda h, m: datetime(2026, 12, 24, h, m)


# --- catch-up policy ---------------------------------------------------------
check("the schedule is 07:30 that day",
      scheduled_for(day) == datetime(2026, 12, 24, 7, 30), scheduled_for(day))
check("earlier in the night is not due yet",
      delivery_decision(at(3, 0)) == "before", delivery_decision(at(3, 0)))
check("the scheduled minute is due",
      delivery_decision(at(7, 30)) == "due", delivery_decision(at(7, 30)))
check("a boot within half an hour is still on time",
      delivery_decision(at(7, 59)) == "due", delivery_decision(at(7, 59)))
check("a boot later than that is a catch-up",
      delivery_decision(at(9, 12)) == "late", delivery_decision(at(9, 12)))
check("a missed day is delivered on the next boot, late",
      delivery_decision(at(9, 12), date(2026, 12, 23)) == "late",
      delivery_decision(at(9, 12), date(2026, 12, 23)))
check("already delivered today is done",
      delivery_decision(at(9, 12), day) == "done",
      delivery_decision(at(9, 12), day))
check("a stamp from the future still counts as done today",
      delivery_decision(at(9, 12), date(2026, 12, 25)) == "done")
check("late starts after the window",
      LATE_AFTER_SECONDS == 30 * 60, LATE_AFTER_SECONDS)

late = late_note(at(9, 12))
check("the late note says when and why",
      "09:12" in late and "07:30" in late, late)

# --- the prompt --------------------------------------------------------------
prompt = build_greeting_prompt(at(7, 30))
for part in ["Thursday, 24 December 2026", "07:30",
             "What we were working on", "Important items",
             "recent history", "Short-Term memory", "memory"]:
    check(f"the prompt carries '{part}'", part in prompt, prompt[:400])
check("news is conditional on web search",
      "ONLY if you can search the web" in prompt
      and "Tier 1 cannot" in prompt, prompt)
check("the prompt never promises the news",
      "Include recent news" not in prompt)
check("an on-time prompt is not a catch-up",
      "catch-up" not in prompt and "delivered at" not in prompt)

late_prompt = build_greeting_prompt(at(9, 12), late=True)
check("a late prompt says it is the catch-up delivery",
      "catch-up delivery" in late_prompt and "09:12" in late_prompt,
      late_prompt[:300])

# --- the offline fallback ----------------------------------------------------
fallback = fallback_greeting(
    at(7, 30),
    work=["fix the call view", "write the report"],
    important=["dentist at 10"],
)
check("the fallback lists what was in progress",
      "fix the call view" in fallback and "write the report" in fallback,
      fallback)
check("the fallback lists what waits on the user",
      "dentist at 10" in fallback, fallback)
check("the fallback admits the daemon was unreachable",
      "could not reach my brain" in fallback, fallback)
check("an on-time fallback has no late note",
      "delivered at" not in fallback, fallback)
check("a late fallback says so",
      "delivered at" in fallback_greeting(at(9, 12), late=True))

minimal = fallback_greeting(at(7, 30))
check("an empty fallback still greets",
      minimal.startswith("Good morning") and "You were working on" not in minimal,
      minimal)

print()
print(f"{passed} passed, {failed} failed")
raise SystemExit(1 if failed else 0)
PY
)
echo "$out"
if printf '%s' "$out" | grep -q ", 0 failed"; then
  echo "PASS: test_morning.sh"
  exit 0
fi
echo "FAIL: test_morning.sh"
exit 1
