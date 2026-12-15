"""Count explicitly reviewed ranges against the frozen inventory without double counting."""

import json
import re
import sys
from collections import defaultdict
from pathlib import Path


def recorded_ranges(lines):
    covered = defaultdict(set)
    for line in lines:
        if not line.startswith("| `"):
            continue
        parts = [cell.strip() for cell in line.split("|")]
        if len(parts) < 5 or not parts[2].startswith("`"):
            continue
        path = re.sub(r"^[0-9a-f]{8,40}:", "", parts[1].strip("`"))
        # Ledger rows use a single blob/range pair or two before/after pairs.
        cells = parts[2:4] if " · " in parts[2] else [f"{parts[2]} · {parts[3]}"]
        for cell in cells:
            match = re.fullmatch(r"`([a-f0-9]{40})` · (\d+(?:–\d+)?(?:、\d+(?:–\d+)?)*|—)", cell)
            if not match:
                raise ValueError(f"Unrecognized range in {line}")
            blob, spans = match.groups()
            if spans == "—":
                continue
            for span in spans.split("、"):
                low, _, high = span.partition("–")
                start, end = int(low), int(high or low)
                if start < 1 or end < start:
                    raise ValueError(f"Invalid interval in {line}")
                covered[path, blob].update(range(start, end + 1))
    return covered


def main():
    directory = Path(__file__).resolve().parent
    inventory = json.loads((directory / "baseline.json").read_text(encoding="utf-8"))
    ledger = (directory / "PROGRESS.zh-CN.md").read_text(encoding="utf-8")
    covered = recorded_ranges(ledger.splitlines())
    complete = partial = reviewed = total = text_files = 0
    for entry in inventory["files"]:
        n = entry["lines"]
        if n is None:
            continue
        path = entry["path"]
        text_files += 1
        total += n
        seen = covered[path, entry["blob"]]
        if seen and max(seen) > n:
            raise ValueError(f"{path} has only {n} lines")
        reviewed += len(seen)
        if seen and len(seen) == n:
            complete += 1
        elif seen:
            partial += 1
        if path in sys.argv[1:]:
            print(f"{path} {len(seen)}/{n}")
            gaps = sorted(set(range(1, n + 1)) - seen)
            for i, line in enumerate(gaps):
                if i == 0 or gaps[i - 1] != line - 1:
                    start = line
                if i + 1 == len(gaps) or gaps[i + 1] != line + 1:
                    print(f"  unread {start}–{line}")
    print(f"{inventory['commit']} / {text_files} text files / {total} lines")
    print(f"{complete} complete / {partial} partial / {reviewed} distinct lines")


if __name__ == "__main__":
    main()
