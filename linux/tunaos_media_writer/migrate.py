""""Move this computer to TunaOS" as a pure state machine, plus the parsers
for what the host tools print. No GTK and no processes here; the
MigrateController runs `bootc status` and `bootc-rebase` and feeds this.

probing → (unavailable | choose) → checking → review → confirm → running
→ (done | failed)
"""

from __future__ import annotations

import enum
import json
import os
import re
from dataclasses import dataclass
from typing import Callable

from . import strings

CATALOG_PATH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "data", "catalog.json")
CONFIRM_WORD = "migrate"


class MigrateStep(enum.Enum):
    PROBING = "probing"
    UNAVAILABLE = "unavailable"
    CHOOSE = "choose"
    CHECKING = "checking"
    REVIEW = "review"
    CONFIRM = "confirm"
    RUNNING = "running"
    DONE = "done"
    FAILED = "failed"


class Unavailable(enum.Enum):
    NOT_BOOTC = "not-bootc"
    PERMISSION = "permission"


class InvalidTransition(RuntimeError):
    pass


class Status(enum.IntEnum):
    """How well an entry is proven, best first (the list order)."""

    GREEN = 0  # an end-to-end run on record (windows-x86_64 status "green")
    VERIFIED = 1  # verified bootable (macos-arm64 "verified")
    EXPERIMENTAL = 2


def entry_status(entry: dict) -> Status:
    """The catalog keeps proof per platform; the `linux` block has none,
    so the entry's best proof elsewhere ranks it."""
    platforms = entry.get("platforms") if isinstance(entry.get("platforms"), dict) else {}
    windows = platforms.get("windows-x86_64")
    if isinstance(windows, dict) and windows.get("status") == "green":
        return Status.GREEN
    macos = platforms.get("macos-arm64")
    if isinstance(macos, dict) and macos.get("verified") is True:
        return Status.VERIFIED
    return Status.EXPERIMENTAL


class Failure(enum.Enum):
    """Why a move failed, for the plain sentence and the next step."""

    NO_SPACE = "no-space"
    NETWORK = "network"
    PERMISSION = "permission"
    INCOMPLETE = "incomplete"  # the bundled tool is missing
    OTHER = "other"


_NO_SPACE = re.compile(r"no space left on device|os error 28|not enough (free )?space|ENOSPC", re.IGNORECASE)
_NETWORK = re.compile(
    r"failed to fetch|error sending request|dns error|name resolution|could not resolve|connection refused"
    r"|connection reset|network is unreachable|timed out|tls handshake",
    re.IGNORECASE,
)


def classify_failure(error: str) -> Failure:
    """The kind of a failed move, from the last line the tool printed."""
    if _NO_SPACE.search(error):
        return Failure.NO_SPACE
    if _NETWORK.search(error):
        return Failure.NETWORK
    return Failure.OTHER


# The stages of a running move (strings.MIGRATE_STAGES), and the output
# lines of bootc-rebase that start each one. Its two routes print
# different markers: `[phaseN]` / `=== Phase N` (composefs) and
# `[pull]` / `[deploy]` / `Bootloader:` (ostree).
_RUN_STAGE_MARKERS = (
    re.compile(r"^Route:|=== Phase 0|\[preflight\]|^phase \d+/\d+: preflight", re.IGNORECASE),
    re.compile(r"^Pulling|=== Pull:|=== Phase [12]\b|\[phase[12]\]|\[pull\]|^phase \d+/\d+: (import|pull)",
               re.IGNORECASE),
    re.compile(r"\[deploy\]|=== Phase [34]\b|\[phase[34]\]|/etc: 3-way merge|^phase \d+/\d+: deploy",
               re.IGNORECASE),
    re.compile(r"\[phase5\]|^Bootloader:|^phase \d+/\d+: bootloader", re.IGNORECASE),
)
RUN_STAGE_COUNT = len(_RUN_STAGE_MARKERS)


def run_stage(line: str) -> int | None:
    """The stage (0-based) that this output line starts, or None."""
    text = line.strip()
    for index in reversed(range(RUN_STAGE_COUNT)):
        if _RUN_STAGE_MARKERS[index].search(text):
            return index
    return None


TUNAOS_REGISTRY = "ghcr.io/tuna-os/"


@dataclass(frozen=True)
class Offer:
    """A catalog entry with a `linux` platform block."""

    id: str
    name: str
    description: str
    emoji: str
    image_ref: str
    desktop_name: str = ""
    base: str = ""
    status: Status = Status.EXPERIMENTAL

    @property
    def tunaos(self) -> bool:
        return self.image_ref.startswith(TUNAOS_REGISTRY)

    @property
    def title(self) -> str:
        """The display rule in catalog/README.md: "TunaOS GNOME" for a
        TunaOS image, the product name ("Bluefin") for any other."""
        if self.tunaos:
            return strings.OFFER_TITLE_TUNAOS.format(desktop=self.desktop_name or self.name)
        return self.name

    @property
    def subtitle(self) -> str:
        """"Based on Fedora 44 · Bonito" for a TunaOS image, "GNOME, based
        on Universal Blue (Fedora)" for any other."""
        based_on = strings.OFFER_BASED_ON.format(base=self.base) if self.base else ""
        if self.tunaos:
            code_name = self.name if self.desktop_name else ""
            return " · ".join(part for part in (based_on, code_name) if part)
        if self.desktop_name and self.base:
            return strings.OFFER_PRODUCT_SUBTITLE.format(desktop=self.desktop_name, base=self.base)
        return self.desktop_name or based_on

    @property
    def experimental(self) -> bool:
        return self.status is Status.EXPERIMENTAL


@dataclass(frozen=True)
class ScanResult:
    """`bootc-rebase scan IMAGE`: compatible is None when no verdict was
    printed (the scan failed); error is then the last stderr line."""

    compatible: bool | None
    reasons: tuple[str, ...] = ()
    error: str = ""


@dataclass(frozen=True)
class PlanResult:
    """`bootc-rebase rebase --target-image IMAGE --plan`."""

    text: str
    ok: bool
    error: str = ""  # a plain sentence when not ok
    detail: str = ""  # the tool's own reason (last stderr line) for "Technical details"


# -- parsers ---------------------------------------------------------
def load_offers(path: str = CATALOG_PATH) -> list[Offer]:
    """Every catalog entry that has a `linux` platform block, in catalog
    order. Raises OSError/ValueError when the file is missing or malformed."""
    with open(path, encoding="utf-8") as fh:
        data = json.load(fh)
    entries = data.get("entries") if isinstance(data, dict) else None
    if not isinstance(entries, list):
        raise ValueError("catalog has no entries")
    offers = []
    for entry in entries:
        linux = entry.get("platforms", {}).get("linux") if isinstance(entry, dict) else None
        if not isinstance(linux, dict) or not isinstance(linux.get("imageRef"), str):
            continue
        offers.append(Offer(
            id=str(entry.get("id", "")),
            name=str(entry.get("name", "")),
            description=str(entry.get("description", "")),
            emoji=str(entry.get("emoji", "")),
            image_ref=linux["imageRef"],
            desktop_name=str(entry.get("desktopName", "")),
            base=str(entry.get("base", "")),
            status=entry_status(entry),
        ))
    return offers


def booted_image(status_json: str) -> str | None:
    """The image a `bootc status --json` host booted ("" when it booted
    something other than a container image), or None when it is not a
    booted bootc system (no `status.booted`)."""
    try:
        data = json.loads(status_json)
    except ValueError:
        return None
    status = data.get("status") if isinstance(data, dict) else None
    booted = status.get("booted") if isinstance(status, dict) else None
    if not isinstance(booted, dict):
        return None
    image = booted.get("image")
    image = image.get("image") if isinstance(image, dict) else None
    ref = image.get("image") if isinstance(image, dict) else None
    return ref if isinstance(ref, str) else ""


_VERDICT = re.compile(r"Compatible:\s+(YES|NO)\b")


def parse_scan(stdout: str) -> ScanResult:
    """The verdict of `bootc-rebase scan IMAGE` (text output): the
    `Compatible: YES|NO` line and the `  - reason` lines under it. `--json`
    does not carry the verdict, so the table is what the tool decides on."""
    lines = stdout.splitlines()
    for i, line in enumerate(lines):
        match = _VERDICT.match(line.strip())
        if match is None:
            continue
        reasons = []
        for reason in lines[i + 1:]:
            if not reason.startswith("  - "):
                break
            reasons.append(reason[4:].strip())
        return ScanResult(match.group(1) == "YES", tuple(reasons))
    return ScanResult(None)


def plan_implemented(stdout: str) -> bool:
    """The `Route:` line of `rebase --plan` names an implemented route."""
    routes = [line for line in stdout.splitlines() if line.startswith("Route:")]
    return bool(routes) and all("not yet implemented" not in line for line in routes)


def last_line(lines: list[str]) -> str:
    return next((line.strip() for line in reversed(lines) if line.strip()), "")


# -- the flow --------------------------------------------------------
class MigrateFlow:
    def __init__(self) -> None:
        self.step = MigrateStep.PROBING
        self.unavailable: Unavailable | None = None
        self.booted: str = ""
        self.offers: list[Offer] = []
        self.selected: Offer | None = None
        self.scan: ScanResult | None = None
        self.plan: PlanResult | None = None
        self.log: list[str] = []
        self.run_stage = 0  # index into strings.MIGRATE_STAGES while running
        self.error = ""  # the raw reason of a failure (last line the tool printed)
        self.failure: Failure | None = None
        self._notice: str | None = None
        self._listeners: list[Callable[["MigrateFlow"], None]] = []
        self._line_listeners: list[Callable[[str], None]] = []

    # -- observation -------------------------------------------------
    def connect(self, listener: Callable[["MigrateFlow"], None]) -> None:
        self._listeners.append(listener)

    def connect_log(self, listener: Callable[[str], None]) -> None:
        """Called with every line the running migration prints."""
        self._line_listeners.append(listener)

    def _changed(self) -> None:
        for listener in list(self._listeners):
            listener(self)

    def _require(self, *steps: MigrateStep) -> None:
        if self.step not in steps:
            raise InvalidTransition(f"{self.step.value} does not accept this")

    def notify(self, message: str) -> None:
        """A one-off message for a toast (the step does not change)."""
        self._notice = message
        self._changed()

    def take_notice(self) -> str | None:
        notice, self._notice = self._notice, None
        return notice

    @property
    def unavailable_message(self) -> str:
        if self.unavailable is Unavailable.PERMISSION:
            return strings.MIGRATE_PROBE_PERMISSION
        return strings.MIGRATE_NOT_BOOTC

    @property
    def visible_offers(self) -> list[Offer]:
        """The offers, minus the image this computer already runs, best
        proven first (catalog order within the same status)."""
        offers = [offer for offer in self.offers if offer.image_ref != self.booted]
        return sorted(offers, key=lambda offer: offer.status)

    @property
    def failure_text(self) -> tuple[str, str]:
        """(title, body) of the failed page in plain words."""
        name = self.selected.title if self.selected else ""
        title = strings.MIGRATE_FAILED_TITLE.format(name=name)
        if self.failure is Failure.NO_SPACE:
            return strings.MIGRATE_NO_SPACE_TITLE, strings.MIGRATE_NO_SPACE.format(name=name)
        if self.failure is Failure.NETWORK:
            return title, strings.MIGRATE_NETWORK.format(name=name)
        if self.failure is Failure.PERMISSION:
            return title, strings.MIGRATE_PERMISSION
        if self.failure is Failure.INCOMPLETE:
            return title, strings.ERROR_HELPER_MISSING
        return title, strings.MIGRATE_FAILED_FALLBACK

    @property
    def can_retry(self) -> bool:
        return self.step is MigrateStep.FAILED and self.failure is not Failure.INCOMPLETE

    @property
    def can_continue(self) -> bool:
        return (self.step is MigrateStep.REVIEW and self.scan is not None and self.scan.compatible is True
                and self.plan is not None and self.plan.ok)

    @property
    def busy(self) -> bool:
        """The host is being changed; nothing may interrupt it."""
        return self.step is MigrateStep.RUNNING

    # -- transitions -------------------------------------------------
    def probe_started(self) -> None:
        self._require(MigrateStep.PROBING, MigrateStep.UNAVAILABLE)
        self.step = MigrateStep.PROBING
        self.unavailable = None
        self._changed()

    def probed(self, booted: str | None, offers: list[Offer], permission_denied: bool = False) -> None:
        """booted: see booted_image(); None = not a bootc system."""
        self._require(MigrateStep.PROBING)
        if permission_denied or booted is None:
            self.unavailable = Unavailable.PERMISSION if permission_denied else Unavailable.NOT_BOOTC
            self.step = MigrateStep.UNAVAILABLE
        else:
            self.booted = booted
            self.offers = offers
            self.step = MigrateStep.CHOOSE
        self._changed()

    def select(self, offer: Offer) -> None:
        self._require(MigrateStep.CHOOSE)
        self.selected = offer
        self.scan = None
        self.plan = None
        self.step = MigrateStep.CHECKING
        self._changed()

    def scanned(self, result: ScanResult) -> None:
        self._require(MigrateStep.CHECKING)
        self.scan = result
        self._checked()

    def planned(self, result: PlanResult) -> None:
        self._require(MigrateStep.CHECKING)
        self.plan = result
        self._checked()

    def _checked(self) -> None:
        if self.scan is not None and self.plan is not None:
            self.step = MigrateStep.REVIEW
        self._changed()

    def proceed(self) -> None:
        """Continue from the review to the typed confirmation."""
        if not self.can_continue:
            raise InvalidTransition("the selected system is not ready to migrate to")
        self.step = MigrateStep.CONFIRM
        self._changed()

    def confirmation_matches(self, text: str) -> bool:
        if self.selected is None:
            return False
        typed = text.strip().casefold()
        accepted = {CONFIRM_WORD, self.selected.name, self.selected.title, self.selected.image_ref}
        return typed in {word.casefold() for word in accepted}

    def start(self, confirmation: str) -> None:
        self._require(MigrateStep.CONFIRM)
        if not self.confirmation_matches(confirmation):
            raise InvalidTransition("confirmation does not match")
        self.log = []
        self.run_stage = 0
        self.error = ""
        self.failure = None
        self.step = MigrateStep.RUNNING
        self._changed()

    def output(self, line: str) -> None:
        self._require(MigrateStep.RUNNING)
        self.log.append(line)
        for listener in list(self._line_listeners):
            listener(line)
        stage = run_stage(line)
        if stage is not None and stage > self.run_stage:
            self.run_stage = stage
            self._changed()

    def finished(self, ok: bool, error: str = "", failure: Failure | None = None) -> None:
        """failure: the kind when the caller knows it; else it is read from
        error, the last line the tool printed."""
        self._require(MigrateStep.RUNNING)
        if ok:
            self.step = MigrateStep.DONE
        else:
            self.error = error
            self.failure = failure or classify_failure(error)
            self.step = MigrateStep.FAILED
        self._changed()

    def back(self) -> None:
        """One page back: review/checking → list, confirm → review,
        failed → list."""
        self._require(MigrateStep.CHECKING, MigrateStep.REVIEW, MigrateStep.CONFIRM, MigrateStep.FAILED)
        if self.step is MigrateStep.CONFIRM:
            self.step = MigrateStep.REVIEW
        else:
            self.step = MigrateStep.CHOOSE
        self._changed()
