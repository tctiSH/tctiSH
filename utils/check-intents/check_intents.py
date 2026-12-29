"""Checks that every Shortcuts action in tctiSH honors Let Shortcuts Run Actions.

App Intents has no hook that runs before an action's perform(), so each action
calls `refuseUnlessAllowed()` itself. This makes forgetting to fail `make lint`
rather than leave the setting quietly doing nothing for that action:

- every action adopts `TctishIntent` (or a protocol refining it, such as
  `SwitchIntent`), never `AppIntent` directly, and
- every perform() starts with `try refuseUnlessAllowed()`, after any log lines.

Only files that import AppIntents are looked at.

Usage: check_intents.py FILE...
"""

import re
import sys

# A type adopting AppIntent itself, rather than through TctishIntent.
DIRECT_ADOPTION = re.compile(r"^\s*(?:struct|class|enum)\s+(\w+)\s*:\s*([^{]+)\{")

# The start of an action's perform().
PERFORM = re.compile(r"^\s*func perform\(")

GATE = "try refuseUnlessAllowed()"


def problems(path):
    with open(path, encoding="utf-8") as source:
        lines = source.read().splitlines()

    if not any(line.strip() == "import AppIntents" for line in lines):
        return

    for number, line in enumerate(lines, start=1):
        adoption = DIRECT_ADOPTION.match(line)
        if adoption:
            conformances = [name.strip() for name in adoption.group(2).split(",")]
            if "AppIntent" in conformances:
                yield (
                    f"{path}:{number}: {adoption.group(1)} adopts AppIntent; "
                    "adopt TctishIntent instead"
                )

        if not PERFORM.match(line):
            continue

        # The body starts after the signature's opening brace, which may be on a later line.
        start = number - 1
        while "{" not in lines[start]:
            start += 1

        for body_number in range(start + 1, len(lines)):
            statement = lines[body_number].strip()
            if not statement or statement.startswith("//") or statement.startswith("Log."):
                continue
            if statement != GATE:
                yield f"{path}:{number}: perform() doesn't start with `{GATE}`"
            break


def main(paths):
    found = [problem for path in paths for problem in problems(path)]
    for problem in found:
        print(problem, file=sys.stderr)
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
