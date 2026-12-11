#!/usr/bin/env python3
"""Drive "Move this computer to TunaOS" of the installed Linux app
(org.tunaos.MediaWriter) like a person: on a headless GNOME Shell, with
keyboard events, against the real host.

The harness runs it on the guest as a normal user, logged in over SSH, on
that user's own session bus (the one systemd --user runs, as on a desktop):

    python3 /var/tmp/app-gui-migrate-driver.py \
        --target-image IMAGE --out DIR --restart-gate FILE

Not in `dbus-run-session`: a bus of its own execs at-spi-bus-launcher
itself, and SELinux on Utah refuses that (run 47377833309). The user bus
starts the accessibility bus through at-spi-dbus-bus.service instead.

What it does:

- Starts `gnome-shell --headless` (Wayland, one virtual monitor) and the app
  with `flatpak run`. The app runs unchanged: no test hooks, no fake host.
- Finds the widgets through AT-SPI (the accessibility bus), by the text that
  the app shows. That text comes from the installed app's own strings.py,
  so this driver pins no sentence.
- Types keys through mutter's RemoteDesktop D-Bus API: Tab moves the focus to
  a widget, Return activates it, and the confirmation is typed character by
  character. AT-SPI only reads the screen, as a screen reader does.
- Saves a screenshot of each step through GNOME Shell's Screenshot API. The
  API answers only to the owners of the names in its allow list (GNOME 51:
  the settings daemon's media keys and the GNOME portal). Neither runs
  without a desktop session, so the driver owns the first free one.

The steps: start page → "Move this computer to TunaOS" → Probe → choose the
offer whose imageRef is IMAGE → Check → Continue → type the name that the
page asks for → "Move to NAME" → wait until the move ends. On "Restart to
finish" the driver writes `done` to DIR/state and waits until FILE exists:
the harness prepares the staged system first. Then it activates "Restart
now". On the failed page it writes `failed: REASON` and exits 1.

The driver prints STEP lines while it runs and one RESULT line at the end:
`RESULT ok <detail>` or `RESULT fail <detail>`.
"""

from __future__ import annotations

import argparse
import os
import subprocess
import sys
import time

import gi

gi.require_version("Atspi", "2.0")
from gi.repository import Atspi, Gio, GLib  # noqa: E402

APP_ID = "org.tunaos.MediaWriter"
# Flatpak binds only the default socket name into the sandbox here.
WAYLAND_DISPLAY = "wayland-0"
MONITOR = "1280x800"
KEY_TAB = 0xFF09
KEY_RETURN = 0xFF0D
MAX_TABS = 120
# The callers that GNOME Shell's Screenshot API accepts (js/ui/screenshot.js).
SCREENSHOT_ALLOWED = (
    "org.gnome.SettingsDaemon.MediaKeys",
    "org.freedesktop.impl.portal.desktop.gnome",
)


class DriverError(RuntimeError):
    pass


def log(message: str) -> None:
    print(f"STEP {time.strftime('%H:%M:%S')} {message}", flush=True)


def app_share_dir() -> str:
    """The installed app's Python package, as the host sees it."""
    location = subprocess.run(
        ["flatpak", "info", "--show-location", APP_ID], check=True, capture_output=True, text=True
    ).stdout.strip()
    return os.path.join(location, "files", "share", "tunaos-media-writer")


# -- session: GNOME Shell, screenshots, keyboard --------------------------
class Session:
    def __init__(self, out: str) -> None:
        self.out = out
        self.bus = Gio.bus_get_sync(Gio.BusType.SESSION)
        self.shell: subprocess.Popen | None = None
        self.app: subprocess.Popen | None = None
        self.keyboard = ""
        self.shots = 0
        self.person = None  # set once the app window is on the accessibility bus

    def call(
        self,
        name: str,
        path: str,
        iface: str,
        method: str,
        args: GLib.Variant | None = None,
        timeout_ms: int = 30000,
    ) -> GLib.Variant:
        return self.bus.call_sync(
            name, path, iface, method, args, None, Gio.DBusCallFlags.NONE, timeout_ms, None
        )

    def has_owner(self, name: str) -> bool:
        reply = self.call(
            "org.freedesktop.DBus",
            "/org/freedesktop/DBus",
            "org.freedesktop.DBus",
            "NameHasOwner",
            GLib.Variant("(s)", (name,)),
        )
        return bool(reply.unpack()[0])

    def check_a11y_bus(self) -> None:
        """libatspi aborts the process when it finds no accessibility bus;
        fail with the reason instead."""
        try:
            address = self.call(
                "org.a11y.Bus", "/org/a11y/bus", "org.a11y.Bus", "GetAddress", timeout_ms=60000
            ).unpack()[0]
        except GLib.Error as exc:
            raise DriverError(f"no accessibility bus: {exc.message}") from exc
        log(f"accessibility bus at {address}")

    def start_shell(self) -> None:
        self.check_a11y_bus()
        # The test user logs in for the first time, and GNOME Shell would put
        # its welcome tour in front of the app. Mark it as shown.
        subprocess.run(
            ["gsettings", "set", "org.gnome.shell", "welcome-dialog-last-shown-version", "'999'"],
            check=True,
        )
        log("starting gnome-shell --headless")
        shell_log = open(os.path.join(self.out, "gnome-shell.log"), "w")  # noqa: SIM115 - lives with the process
        self.shell = subprocess.Popen(
            [
                "gnome-shell",
                "--headless",
                "--wayland",
                "--no-x11",
                "--wayland-display",
                WAYLAND_DISPLAY,
                "--virtual-monitor",
                MONITOR,
            ],
            stdout=shell_log,
            stderr=subprocess.STDOUT,
        )
        wait_for(
            lambda: (
                self.has_owner("org.gnome.Shell.Screenshot")
                and self.has_owner("org.gnome.Mutter.RemoteDesktop")
            ),
            120,
            "GNOME Shell's Screenshot and RemoteDesktop services",
            alive=lambda: self.shell.poll() is None,
        )
        # The Screenshot API checks the caller against its allow list.
        for name in SCREENSHOT_ALLOWED:
            reply = self.call(
                "org.freedesktop.DBus",
                "/org/freedesktop/DBus",
                "org.freedesktop.DBus",
                "RequestName",
                GLib.Variant("(su)", (name, 4)),  # 4: DBUS_NAME_FLAG_DO_NOT_QUEUE
            )
            if reply.unpack()[0] == 1:  # 1: the primary owner
                log(f"owns {name} for the Screenshot API")
                break
        else:
            raise DriverError("every name on the Screenshot API's allow list has an owner")
        session = self.call(
            "org.gnome.Mutter.RemoteDesktop",
            "/org/gnome/Mutter/RemoteDesktop",
            "org.gnome.Mutter.RemoteDesktop",
            "CreateSession",
        ).unpack()[0]
        self.call(
            "org.gnome.Mutter.RemoteDesktop",
            session,
            "org.gnome.Mutter.RemoteDesktop.Session",
            "Start",
        )
        self.keyboard = session
        log(f"gnome-shell is up; keyboard session {session}")

    def start_app(self) -> None:
        log(f"flatpak run {APP_ID}")
        env = dict(os.environ, WAYLAND_DISPLAY=WAYLAND_DISPLAY, GDK_BACKEND="wayland")
        env.pop("DISPLAY", None)
        app_log = open(os.path.join(self.out, "app.log"), "w")  # noqa: SIM115 - lives with the process
        self.app = subprocess.Popen(
            ["flatpak", "run", APP_ID], env=env, stdout=app_log, stderr=subprocess.STDOUT
        )

    def screenshot(self, name: str) -> None:
        self.shots += 1
        path = os.path.join(self.out, f"{self.shots:02d}-{name}.png")
        time.sleep(0.6)  # let a page transition finish
        try:
            ok, _used = self.call(
                "org.gnome.Shell.Screenshot",
                "/org/gnome/Shell/Screenshot",
                "org.gnome.Shell.Screenshot",
                "Screenshot",
                GLib.Variant("(bbs)", (False, False, path)),
            ).unpack()
        except GLib.Error as exc:
            raise DriverError(f"screenshot {path}: {exc.message}") from exc
        if not ok:
            raise DriverError(f"screenshot {path}: GNOME Shell refused")
        log(f"screenshot {path}")

    def key(self, keysym: int) -> None:
        for pressed in (True, False):
            self.call(
                "org.gnome.Mutter.RemoteDesktop",
                self.keyboard,
                "org.gnome.Mutter.RemoteDesktop.Session",
                "NotifyKeyboardKeysym",
                GLib.Variant("(ub)", (keysym, pressed)),
            )
            time.sleep(0.03)

    def type_text(self, text: str) -> None:
        for char in text:
            code = ord(char)
            # Latin-1 keysyms equal the code point; others are 0x01000000 + it.
            self.key(code if 0x20 <= code <= 0x7E or 0xA0 <= code <= 0xFF else 0x01000000 + code)
            time.sleep(0.05)

    def stop(self) -> None:
        for proc in (self.app, self.shell):
            if proc is not None and proc.poll() is None:
                proc.terminate()


def wait_for(check, timeout: float, what: str, alive=lambda: True, interval: float = 0.25):
    deadline = time.monotonic() + timeout
    while True:
        result = check()
        if result:
            return result
        if not alive():
            raise DriverError(f"stopped while waiting for {what}")
        if time.monotonic() > deadline:
            raise DriverError(f"timed out after {int(timeout)}s waiting for {what}")
        time.sleep(interval)


# -- the accessibility tree ------------------------------------------------
def state(node, kind) -> bool:
    try:
        return node.get_state_set().contains(kind)
    except GLib.Error:
        return False


def walk(node, showing_only: bool = True):
    """Every descendant; with showing_only, only the ones on screen."""
    try:
        count = node.get_child_count()
    except GLib.Error:
        return
    for index in range(count):
        try:
            child = node.get_child_at_index(index)
        except GLib.Error:
            continue
        if child is None or (showing_only and not state(child, Atspi.StateType.SHOWING)):
            continue
        yield child
        yield from walk(child, showing_only)


def name_of(node) -> str:
    try:
        return node.get_name() or ""
    except GLib.Error:
        return ""


def role_of(node) -> str:
    try:
        return node.get_role_name() or ""
    except GLib.Error:
        return ""


def text_of(node) -> str:
    try:
        if "Text" not in node.get_interfaces():
            return ""
        return Atspi.Text.get_text(node, 0, Atspi.Text.get_character_count(node)) or ""
    except GLib.Error:
        return ""


def find(root, role: str | None = None, name: str | None = None, predicate=None, showing=True):
    """The first match; showing=False also finds rows scrolled out of view."""
    for node in walk(root, showing_only=showing):
        if role is not None and role_of(node) != role:
            continue
        if name is not None and name_of(node) != name:
            continue
        if predicate is not None and not predicate(node):
            continue
        return node
    return None


def labels(root) -> list[str]:
    return [name_of(node) for node in walk(root) if role_of(node) == "label" and name_of(node)]


def find_app(window_title: str):
    desktop = Atspi.get_desktop(0)
    # No main loop runs here, so libatspi never hears of new apps: ask again.
    desktop.clear_cache()
    for index in range(desktop.get_child_count()):
        try:
            app = desktop.get_child_at_index(index)
            frames = (
                [app.get_child_at_index(i) for i in range(app.get_child_count())] if app else []
            )
        except GLib.Error:
            continue
        if any(
            role_of(frame) == "frame" and name_of(frame) == window_title
            for frame in frames
            if frame
        ):
            app.set_cache_mask(Atspi.Cache.NONE)
            return app
    return None


def desktop_apps() -> list[str]:
    desktop = Atspi.get_desktop(0)
    desktop.clear_cache()
    return [name_of(desktop.get_child_at_index(i)) for i in range(desktop.get_child_count())]


# -- the person ---------------------------------------------------------------
class Person:
    def __init__(self, session: Session, app) -> None:
        self.session = session
        self.app = app

    def wait(self, what: str, timeout: float, **query):
        return wait_for(lambda: find(self.app, **query), timeout, what, alive=self.app_alive)

    def app_alive(self) -> bool:
        return self.session.app is not None and self.session.app.poll() is None

    def tab_to(self, predicate, what: str):
        """Tab until the focused widget matches; it is returned. GTK puts a
        row that is scrolled out of view on the accessibility bus only when
        the focus scrolls it in, so a list is searched this way."""
        for _ in range(MAX_TABS):
            focused = find(self.app, predicate=lambda node: state(node, Atspi.StateType.FOCUSED))
            if focused is not None and predicate(focused):
                return focused
            self.session.key(KEY_TAB)
            time.sleep(0.15)
        raise DriverError(f"Tab never reached {what}")

    def activate(self, node, what: str) -> None:
        """Tab until node has the focus, then press Return."""
        for _ in range(MAX_TABS):
            if state(node, Atspi.StateType.FOCUSED):
                log(f"activate {what}")
                self.session.key(KEY_RETURN)
                return
            self.session.key(KEY_TAB)
            time.sleep(0.12)
        raise DriverError(f"Tab never reached {what}")

    def focus(self, node, what: str) -> None:
        for _ in range(MAX_TABS):
            if state(node, Atspi.StateType.FOCUSED):
                return
            self.session.key(KEY_TAB)
            time.sleep(0.12)
        raise DriverError(f"Tab never reached {what}")

    def dump(self, name: str) -> None:
        """The text of the window next to the screenshot of the same step:
        `*` marks the focus, `-` a disabled widget, `~` one that is not on
        screen (scrolled out of view or on a hidden page)."""
        path = os.path.join(self.session.out, f"{self.session.shots:02d}-{name}.txt")
        with open(path, "w", encoding="utf-8") as fh:
            for node in walk(self.app, showing_only=False):
                label = name_of(node) or (
                    text_of(node) if role_of(node) in ("label", "text") else ""
                )
                if not label:
                    continue
                flags = "*" if state(node, Atspi.StateType.FOCUSED) else ""
                flags += "" if state(node, Atspi.StateType.SENSITIVE) else "-"
                flags += "" if state(node, Atspi.StateType.SHOWING) else "~"
                fh.write(f"[{role_of(node)}]{flags} {label}\n")


def run(args, session: Session) -> str:
    sys.path.insert(0, app_share_dir())
    from tunaos_media_writer import strings  # the installed app's own text
    from tunaos_media_writer.migrate import RUN_STAGE_COUNT, load_offers

    offers = [
        offer
        for offer in load_offers(
            os.path.join(app_share_dir(), "tunaos_media_writer", "data", "catalog.json")
        )
        if offer.image_ref == args.target_image
    ]
    if len(offers) != 1:
        raise DriverError(f"the app's catalog has {len(offers)} offers for {args.target_image}")
    offer = offers[0]
    title = offer.title
    log(f"target offer: {offer.id} shown as {title!r} ({offer.subtitle})")

    session.start_shell()
    session.start_app()
    try:
        app = wait_for(
            lambda: find_app(strings.APP_NAME),
            180,
            "the app window on the accessibility bus",
            alive=lambda: session.app.poll() is None,
        )
    except DriverError as exc:
        raise DriverError(f"{exc}; apps on the bus: {desktop_apps()}") from exc
    person = Person(session, app)
    session.person = person

    # 1. The start page.
    row = person.wait("the start page", 60, role="list item", name=strings.MODE_MIGRATE)
    session.screenshot("start")
    person.dump("start")
    person.activate(row, strings.MODE_MIGRATE)

    # 2. Probe, then the list of systems.
    log("probing this computer (bootc status, pkexec bootc status, bootc-rebase status)")
    wait_for(
        lambda: (
            find(app, role="label", name=strings.MIGRATE_CHOOSE_TITLE)
            or find(app, role="label", name=strings.MIGRATE_UNAVAILABLE_TITLE)
        ),
        300,
        "the probe",
        alive=person.app_alive,
    )
    if find(app, role="label", name=strings.MIGRATE_UNAVAILABLE_TITLE):
        session.screenshot("unavailable")
        person.dump("unavailable")
        raise DriverError("the probe says: " + " / ".join(labels(app)))

    def offer_row(node) -> bool:
        return any(
            # The label is the subtitle, then the description, then (for a
            # named edition) "Code name: X": match on the leading subtitle.
            name_of(child).startswith(offer.subtitle)
            for child in walk(node, showing_only=False)
            if role_of(child) == "label"
        )

    target = person.tab_to(
        lambda node: role_of(node) == "list item" and name_of(node) == title and offer_row(node),
        f"the row of {title}",
    )
    experimental = any(
        name_of(child) == strings.MIGRATE_EXPERIMENTAL for child in walk(target, showing_only=False)
    )
    log(f"{title} is listed{' with the Experimental tag' if experimental else ''}")
    session.screenshot("choose")
    person.dump("choose")
    person.activate(target, title)

    # 3. The check: scan + plan, then the verdict.
    log("checking (bootc-rebase scan, bootc-rebase rebase --plan)")
    try:
        person.wait(
            "the check to start", 30, role="label", name=strings.MIGRATE_CHECKING.format(name=title)
        )
        session.screenshot("checking")
    except DriverError:
        log("the check finished before its page could be captured")
    verdicts = (strings.MIGRATE_COMPATIBLE, strings.MIGRATE_INCOMPATIBLE, strings.MIGRATE_UNCHECKED)
    # The scan reads the target's kernel from the registry: minutes.
    wait_for(
        lambda: any(find(app, role="label", name=verdict) for verdict in verdicts),
        1200,
        "the verdict",
        alive=person.app_alive,
    )
    continue_button = person.wait("Continue", 10, role="button", name=strings.CONTINUE)
    log(
        "verdict: " + next(verdict for verdict in verdicts if find(app, role="label", name=verdict))
    )
    session.screenshot("review")
    person.dump("review")
    details = find(app, name=strings.TECHNICAL_DETAILS)
    if details is not None:
        person.activate(details, strings.TECHNICAL_DETAILS)
        time.sleep(1)
        session.screenshot("review-details")
        person.dump("review-details")
    if not state(continue_button, Atspi.StateType.SENSITIVE):
        raise DriverError("Continue is disabled on the review: " + " / ".join(labels(app)))
    person.activate(continue_button, strings.CONTINUE)

    # 4. Confirm: type the name that the page asks for.
    body = person.wait(
        "the confirmation",
        30,
        role="label",
        predicate=lambda node: name_of(node).startswith(
            strings.MIGRATE_CONFIRM_BODY.split("{", 1)[0]
        ),
    )
    asked = name_of(body).split("“", 1)[1].split("”", 1)[0]
    log(f"the page asks to type {asked!r}")
    entry = person.wait(
        "the entry",
        10,
        predicate=lambda node: (
            state(node, Atspi.StateType.EDITABLE) and "Text" in node.get_interfaces()
        ),
    )
    start = person.wait(
        "the start button", 10, role="button", name=strings.MIGRATE_START.format(name=title)
    )
    if state(start, Atspi.StateType.SENSITIVE):
        raise DriverError("the start button is enabled before anything was typed")
    person.focus(entry, strings.MIGRATE_CONFIRM_ENTRY)
    session.type_text(asked)
    wait_for(lambda: text_of(entry) == asked, 10, f"the entry to show {asked!r}")
    wait_for(lambda: state(start, Atspi.StateType.SENSITIVE), 10, "the start button to enable")
    session.screenshot("confirm")
    person.dump("confirm")
    person.activate(start, strings.MIGRATE_START.format(name=title))

    # 5. The move: pkexec bootc-rebase rebase --target-image IMAGE.
    stage_names = [
        strings.PROGRESS_STEP.format(
            current=index + 1,
            total=RUN_STAGE_COUNT,
            name=strings.MIGRATE_STAGES[index].format(name=title),
        )
        for index in range(RUN_STAGE_COUNT)
    ]
    person.wait(
        "the running page", 60, role="label", name=strings.MIGRATE_RUNNING.format(name=title)
    )
    seen = set()
    deadline = time.monotonic() + args.run_timeout
    outcome = ""
    while time.monotonic() < deadline:
        if not person.app_alive():
            raise DriverError("the app quit during the move")
        for index, stage in enumerate(stage_names):
            if index not in seen and find(app, role="label", name=stage):
                seen.add(index)
                log(f"running: {stage}")
                session.screenshot(f"running-{index + 1}")
        if find(app, role="label", name=strings.MIGRATE_DONE_TITLE):
            outcome = "done"
            break
        if find(app, role="button", name=strings.MIGRATE_OTHER_SYSTEM):
            outcome = "failed"
            break
        time.sleep(2)
    if not outcome:
        session.screenshot("timeout")
        raise DriverError(f"the move did not end within {args.run_timeout}s")
    if outcome == "failed":
        session.screenshot("failed")
        person.dump("failed")
        reason = " / ".join(labels(app))
        write_state(args.out, f"failed: {reason}")
        raise DriverError(f"the move failed: {reason}")

    # 6. Restart now: after the harness has prepared the staged system.
    reboot = person.wait("Restart now", 10, role="button", name=strings.MIGRATE_REBOOT)
    session.screenshot("done")
    person.dump("done")
    log("the app says: " + " / ".join(labels(app)))
    write_state(args.out, "done")
    log(f"waiting for {args.restart_gate}")
    wait_for(
        lambda: os.path.exists(args.restart_gate), args.gate_timeout, args.restart_gate, interval=1
    )
    person.activate(reboot, strings.MIGRATE_REBOOT)
    # The host goes down now and takes this process with it. Still running
    # after a minute means that the restart failed (the app shows a toast).
    time.sleep(60)
    raise DriverError("the computer did not restart: " + " / ".join(labels(app)))


def write_state(out: str, text: str) -> None:
    path = os.path.join(out, "state")
    with open(path + ".tmp", "w", encoding="utf-8") as fh:
        fh.write(text + "\n")
    os.replace(path + ".tmp", path)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n", 1)[0])
    parser.add_argument("--target-image", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--restart-gate", required=True)
    parser.add_argument("--run-timeout", type=int, default=5400)
    parser.add_argument("--gate-timeout", type=int, default=1800)
    args = parser.parse_args()
    os.makedirs(args.out, exist_ok=True)
    Atspi.init()
    session = Session(args.out)
    try:
        run(args, session)
    except DriverError as exc:
        if session.person is not None:  # what the screen showed when it went wrong
            try:
                session.screenshot("error")
                session.person.dump("error")
            except (DriverError, GLib.Error) as shot_error:
                print(f"no error screenshot: {shot_error}", flush=True)
        print(f"RESULT fail {exc}", flush=True)
        if not os.path.exists(os.path.join(args.out, "state")):
            write_state(args.out, f"failed: {exc}")
        return 1
    except Exception as exc:  # noqa: BLE001 - report and exit non-zero
        import traceback

        traceback.print_exc()
        print(f"RESULT fail {type(exc).__name__}: {exc}", flush=True)
        write_state(args.out, f"failed: {type(exc).__name__}: {exc}")
        return 1
    finally:
        session.stop()
    print("RESULT ok", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
