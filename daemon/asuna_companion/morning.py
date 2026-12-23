"""The morning greeting: what Asuna says at ~07:30, and when to deliver it.

Two halves, both testable without a clock, a desktop or a daemon:

- ``build_greeting_prompt(now)`` is the turn the morning job sends to the
  daemon. The model already holds the conversation, the memory files and the
  reminder tools, so it writes the greeting from real context instead of this
  module re-reading the vault. The news section is conditional on web search:
  Tier 1 denies ``websearch``, Tier 2 allows it, so the prompt asks for news
  only "if you can search the web" and a tier that cannot simply writes the
  rest - the greeting never promises something the tier cannot do.
- ``delivery_decision(now, last_delivered)`` is the catch-up policy. The
  systemd timer fires daily at 07:30 with ``Persistent=true``, so a machine
  that was off runs the job on its next boot; a stamp file keeps it from
  delivering twice and lets a late delivery say that it is late.

The job itself (tools/asuna-morning.py) is the thin part: read the stamp, ask
the daemon, deliver with notify-send, stamp.
"""
from datetime import datetime, time

#: The scheduled local time.
MORNING = time(7, 30)

#: After this many seconds past 07:30 a delivery is a catch-up, not on time.
LATE_AFTER_SECONDS = 30 * 60


def scheduled_for(day):
    """The morning of [day] as a datetime."""
    return datetime.combine(day, MORNING)


def delivery_decision(now, last_delivered=None):
    """Whether to deliver at [now]: before | due | late | done.

    ``last_delivered`` is the date of the last delivery (or None). A machine
    that was off at 07:30 fires the persistent timer on boot, hours later -
    that delivery is ``late`` and says so, instead of pretending it is 07:30.
    """
    if now.time() < MORNING:
        return "before"
    if last_delivered is not None and last_delivered >= now.date():
        return "done"
    elapsed = (now - scheduled_for(now.date())).total_seconds()
    return "due" if elapsed <= LATE_AFTER_SECONDS else "late"


def late_note(now):
    """The parenthetical a catch-up greeting opens with, or '' when on time."""
    return f"(delivered at {now:%H:%M} - the machine was off at 07:30)"


def build_greeting_prompt(now, late=False):
    """The message the morning job sends to Asuna's daemon.

    Every section names where the content comes from, so the model uses the
    real context instead of inventing a day. The news section is a
    conditional: a tier whose model cannot search the web (Tier 1 denies the
    tool) skips it and still has a complete greeting.
    """
    lines = [
        f"It is {now:%H:%M} on {now:%A, %d %B %Y}.",
    ]
    if late:
        lines.append(late_note(now) + " ")
        lines.append(
            "This is the catch-up delivery of the 07:30 greeting: mention "
            "that it is late, and summarise what happened since."
        )
    lines += [
        "Write my morning greeting. Keep it short and in your own voice - "
        "a few sentences plus a small list, not an essay. Include:",
        "- What we were working on: the last few things I asked you, from "
        "this conversation's recent history.",
        "- Important items: anything overdue, due today, or waiting on me "
        "from the reminders and from Short-Term memory.",
        "- Recent news, ONLY if you can search the web in this session "
        "(Tier 2 can; Tier 1 cannot - if you cannot, skip the news entirely "
        "instead of guessing it).",
        "- Anything else useful you find in memory: an open question, a "
        "promise I made, something I should not forget today.",
        "Do not greet me twice if the conversation already has a greeting "
        "today. End with one line naming the first thing worth doing.",
    ]
    return "\n".join(lines)


def fallback_greeting(now, work=(), important=(), late=False):
    """The plain-text greeting when the daemon cannot answer.

    No model, no news, no memory: only what the caller could read locally.
    It is honest about the missing part, so an offline morning still tells
    the user why the greeting is thin.
    """
    lines = [f"Good morning - it is {now:%H:%M}."]
    if late:
        lines.append(late_note(now))
    if work:
        lines.append("")
        lines.append("You were working on:")
        lines += [f"- {item}" for item in work]
    if important:
        lines.append("")
        lines.append("Waiting on you:")
        lines += [f"- {item}" for item in important]
    lines.append("")
    lines.append(
        "I could not reach my brain for the full update"
        "; open the chat and I will catch you up."
    )
    return "\n".join(lines)
