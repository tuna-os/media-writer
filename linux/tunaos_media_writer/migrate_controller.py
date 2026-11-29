"""Runs the host commands of "Move this computer to TunaOS" and feeds the
results into MigrateFlow. The window only calls the public methods here.

- probe: `bootc status --json`, unprivileged first; bootc needs root on a
  booted bootc system, so a failure is retried through pkexec. A host
  without bootc fails both without a password prompt.
- check: `bootc-rebase scan IMAGE` and `bootc-rebase rebase --target-image
  IMAGE --plan`, unprivileged, side by side.
- migrate: `pkexec bootc-rebase rebase --target-image IMAGE`, output
  streamed line by line.
- reboot: `systemctl reboot`.
"""

from __future__ import annotations

import signal
from typing import Callable

from gi.repository import GLib

from . import strings
from .helper import LineProcess
from .host import PKEXEC_DISMISSED, PKEXEC_NOT_AUTHORIZED, Host
from .migrate import (
    CATALOG_PATH,
    Failure,
    MigrateFlow,
    MigrateStep,
    Offer,
    PlanResult,
    ScanResult,
    booted_image,
    last_line,
    load_offers,
    parse_scan,
    plan_implemented,
)


def _denied(code: int, stderr: list[str]) -> bool:
    """pkexec refused: the password dialog was dismissed, or the user may
    not authenticate (127 is also pkexec's "program not found")."""
    return code == PKEXEC_DISMISSED or (
        code == PKEXEC_NOT_AUTHORIZED and any("Not authorized" in line for line in stderr))


class MigrateController:
    def __init__(self, flow: MigrateFlow, host: Host, catalog_path: str = CATALOG_PATH) -> None:
        self.flow = flow
        self.host = host
        self._catalog_path = catalog_path
        self.details: list[str] = []
        self._probed = False
        self._checks: list[LineProcess] = []
        self._check_generation = 0
        self._job: LineProcess | None = None

    # -- plumbing ----------------------------------------------------
    def _run(self, argv: list[str], on_exit: Callable[[int, list[str], list[str]], None]) -> LineProcess | None:
        """Start argv; on_exit(code, stdout lines, stderr lines). Returns
        None (and logs why) when it could not be started."""
        out: list[str] = []
        err: list[str] = []

        def on_line(stream: str, line: str) -> None:
            (out if stream == "stdout" else err).append(line)

        def exited(code: int) -> None:
            self.details.extend(proc.log)
            on_exit(code, out, err)

        proc = LineProcess(argv, exited, on_line, null_stdin=True)
        try:
            proc.start()
        except GLib.Error as exc:
            self.details.append(f"$ {' '.join(argv)}\n{exc.message}")
            return None
        return proc

    def _rebase(self, *args: str) -> list[str]:
        return [self.host.rebase_binary(), *args]

    # -- probe -------------------------------------------------------
    def enter(self) -> None:
        """The Migrate mode was opened: probe the host once."""
        if not self._probed:
            self.probe()

    def probe(self) -> None:
        self._probed = True
        self.flow.probe_started()
        self._status(privileged=False)

    def _status(self, privileged: bool) -> None:
        def on_exit(code: int, out: list[str], err: list[str]) -> None:
            if code == 0:
                self._finish_probe(booted_image("\n".join(out)))
            elif not privileged:
                self._status(privileged=True)
            else:
                self._finish_probe(None, _denied(code, err))

        proc = self._run(self.host.argv(["bootc", "status", "--json"], privileged), on_exit)
        if proc is None:
            if privileged:
                self._finish_probe(None)
            else:
                self._status(privileged=True)

    def _finish_probe(self, booted: str | None, denied: bool = False) -> None:
        offers: list[Offer] = []
        if booted is not None:
            try:
                offers = load_offers(self._catalog_path)
            except (OSError, ValueError) as exc:
                self.details.append(f"{self._catalog_path}: {exc}")
        self.flow.probed(booted, offers, permission_denied=denied)

    # -- check -------------------------------------------------------
    def select(self, offer: Offer) -> None:
        self.flow.select(offer)
        self._check_generation += 1
        generation = self._check_generation

        def current() -> bool:
            return generation == self._check_generation and self.flow.step is MigrateStep.CHECKING

        def scanned(code: int, out: list[str], err: list[str]) -> None:
            if not current():
                return
            result = parse_scan("\n".join(out)) if code == 0 else ScanResult(None)
            if result.compatible is None:
                result = ScanResult(None, error=last_line(err) or strings.MIGRATE_CHECK_FAILED)
            self.flow.scanned(result)

        def planned(code: int, out: list[str], err: list[str]) -> None:
            if not current():
                return
            text = "\n".join(out).strip()
            if code != 0:
                self.flow.planned(PlanResult(text, False, last_line(err) or strings.MIGRATE_CHECK_FAILED))
            elif not plan_implemented(text):
                self.flow.planned(PlanResult(text, False, strings.MIGRATE_ROUTE_NOT_READY))
            else:
                self.flow.planned(PlanResult(text, True))

        self._checks = []
        for args, done in (
            (("scan", offer.image_ref), scanned),
            (("rebase", "--target-image", offer.image_ref, "--plan"), planned),
        ):
            proc = self._run(self.host.argv(self._rebase(*args)), done)
            if proc is None:
                if not current():
                    return
                if done is scanned:
                    self.flow.scanned(ScanResult(None, error=strings.ERROR_HELPER_MISSING))
                else:
                    self.flow.planned(PlanResult("", False, strings.ERROR_HELPER_MISSING))
            else:
                self._checks.append(proc)

    def _stop_checks(self) -> None:
        self._check_generation += 1
        for proc in self._checks:
            proc.signal(signal.SIGTERM)
        self._checks = []

    def back(self) -> None:
        if self.flow.step in (MigrateStep.CHECKING, MigrateStep.REVIEW):
            self._stop_checks()
        self.flow.back()

    def retry(self) -> None:
        """After a failed move: check the same system again, then review."""
        offer = self.flow.selected
        self.flow.back()
        self.select(offer)

    # -- migrate -----------------------------------------------------
    def start(self, confirmation: str) -> None:
        self.flow.start(confirmation)
        offer = self.flow.selected
        stderr: list[str] = []

        def on_line(stream: str, line: str) -> None:
            if stream == "stderr":
                stderr.append(line)
            self.flow.output(line)

        def on_exit(code: int) -> None:
            self._job = None
            self.details.extend(proc.log)
            if code == 0:
                self.flow.finished(True)
            elif code == PKEXEC_DISMISSED:
                self.flow.finished(False, last_line(stderr), Failure.PERMISSION)
            else:
                self.flow.finished(False, last_line(stderr))

        argv = self.host.argv(self._rebase("rebase", "--target-image", offer.image_ref), privileged=True)
        proc = LineProcess(argv, on_exit, on_line, null_stdin=True)
        try:
            proc.start()
        except GLib.Error as exc:
            self.details.append(f"$ {' '.join(argv)}\n{exc.message}")
            self.flow.finished(False, exc.message, Failure.INCOMPLETE)
            return
        self._job = proc

    def reboot(self) -> None:
        def on_exit(code: int, _out: list[str], _err: list[str]) -> None:
            if code != 0:
                self.flow.notify(strings.MIGRATE_REBOOT_FAILED)

        if self._run(self.host.argv(["systemctl", "reboot"]), on_exit) is None:
            self.flow.notify(strings.MIGRATE_REBOOT_FAILED)

    def shutdown(self) -> None:
        # Only the read-only checks: a running migration is not interrupted.
        self._stop_checks()
