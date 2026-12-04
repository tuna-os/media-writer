#!/usr/bin/env python3
"""Drive the installed Linux app (org.tunaos.MediaWriter) on a migrated
system: open "Move this computer to TunaOS" against the REAL host, check
that the choose page offers the way back, and activate one of its rows the
way a person does (the row, then the dialog's button).

Runs inside the Flatpak, on a GTK Broadway display:

    flatpak run --filesystem=/var/tmp --env=GDK_BACKEND=broadway \
        --env=BROADWAY_DISPLAY=:5 --command=python3 org.tunaos.MediaWriter \
        /var/tmp/app-way-back-driver.py {probe|go-back|remove} --out DIR

Prints one RESULT line: `RESULT ok <detail>` or `RESULT fail <detail>`.
`go-back` ends when the app has started `bootc-rebase undo --reboot`; the
host then restarts, so the harness checks the old system after the reboot.
"""

import argparse
import os
import sys
import time

sys.path.append("/app/share/tunaos-media-writer")
os.environ.setdefault("GSK_RENDERER", "cairo")

import gi  # noqa: E402

gi.require_version("Graphene", "1.0")
from gi.repository import GLib, Graphene  # noqa: E402
from tunaos_media_writer.app import Application  # noqa: E402
from tunaos_media_writer.migrate import MigrateStep  # noqa: E402
from tunaos_media_writer.modes import Mode  # noqa: E402
from tunaos_media_writer.window import Gtk  # noqa: E402

TIMEOUT = 180


def capture(window, path: str) -> None:
    context = GLib.MainContext.default()
    deadline = time.monotonic() + 5
    while True:
        width, height = window.get_width(), window.get_height()
        snapshot = Gtk.Snapshot()
        Gtk.WidgetPaintable.new(window).snapshot(snapshot, width, height)
        node = snapshot.to_node()
        if node is not None or time.monotonic() > deadline:
            break
        context.iteration(False)
        time.sleep(0.02)
    if node is None:
        return
    bounds = Graphene.Rect().init(0, 0, width, height)
    texture = window.get_native().get_renderer().render_texture(node, bounds)
    texture.save_to_png(path)
    print(f"screenshot {path}", flush=True)


def scenario(app, action: str, out: str, result: dict):
    win = app.window
    migrate = win.migrate
    flow = migrate.flow
    notices = []
    add_toast = win.toasts.add_toast

    def record(toast):
        notices.append(toast.get_title())
        add_toast(toast)

    win.toasts.add_toast = record
    win.modes.set(Mode.MIGRATE)
    migrate.controller.enter()
    yield lambda: flow.step not in (MigrateStep.PROBING,)
    if flow.step is not MigrateStep.CHOOSE:
        reason = flow.unavailable_message if flow.unavailable else ""
        result["fail"] = f"probe ended at {flow.step.value}: {reason}"
        return
    capture(win, os.path.join(out, "app-choose.png"))
    if flow.way_back_to is None or not migrate.go_back_group.get_visible():
        result["fail"] = "the choose page offers no way back"
        return
    print(f"go-back row: {migrate.go_back_row.get_title()}", flush=True)
    print(f"remove row: {migrate.remove_row.get_title()}", flush=True)
    if action == "probe":
        result["ok"] = f"way back offered: {migrate.go_back_row.get_title()}"
        return
    if action == "go-back":
        migrate.go_back_row.emit("activated")
        yield lambda: getattr(migrate, "go_back_dialog", None) is not None
        capture(win, os.path.join(out, "app-go-back-dialog.png"))
        migrate.go_back_dialog.emit("response", "go-back")
        migrate.go_back_dialog.force_close()
        yield lambda: flow.going_back
        print("go-back started: bootc-rebase undo --reboot", flush=True)
        # Success restarts the host; a failure clears going_back with a notice.
        yield lambda: not flow.going_back
        result["fail"] = f"go back failed: {notices[-1] if notices else 'no notice'}"
        return
    if action == "remove":
        migrate.remove_row.emit("activated")
        yield lambda: getattr(migrate, "remove_dialog", None) is not None
        capture(win, os.path.join(out, "app-remove-dialog.png"))
        migrate.remove_dialog.emit("response", "remove")
        migrate.remove_dialog.force_close()
        yield lambda: flow.removing
        yield lambda: not flow.removing
        capture(win, os.path.join(out, "app-after-remove.png"))
        if flow.way_back_to is None and not migrate.go_back_group.get_visible():
            result["ok"] = f"removed: {notices[-1] if notices else ''}"
        else:
            result["fail"] = f"remove failed: {notices[-1] if notices else 'no notice'}"
        return


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=("probe", "go-back", "remove"))
    parser.add_argument("--out", required=True)
    args = parser.parse_args()
    os.makedirs(args.out, exist_ok=True)
    app = Application()
    result: dict = {}
    state = {"steps": None, "wait": None, "deadline": 0.0}

    def tick() -> bool:
        if app.window is None:
            return GLib.SOURCE_CONTINUE
        if state["steps"] is None:
            state["steps"] = scenario(app, args.action, args.out, result)
            state["deadline"] = time.monotonic() + TIMEOUT
        try:
            wait = state["wait"]
            if wait is not None and not wait():
                if time.monotonic() > state["deadline"]:
                    result.setdefault("fail", f"timed out at {app.window.migrate.flow.step.value}")
                    app.quit()
                    return GLib.SOURCE_REMOVE
                return GLib.SOURCE_CONTINUE
            state["wait"] = next(state["steps"]) or (lambda: True)
            state["deadline"] = time.monotonic() + TIMEOUT
        except StopIteration:
            app.quit()
            return GLib.SOURCE_REMOVE
        except Exception as exc:  # noqa: BLE001 - report and exit non-zero
            import traceback

            traceback.print_exc()
            result["fail"] = f"{type(exc).__name__}: {exc}"
            app.quit()
            return GLib.SOURCE_REMOVE
        return GLib.SOURCE_CONTINUE

    GLib.timeout_add(100, tick)
    app.run([sys.argv[0]])
    if "ok" in result:
        print(f"RESULT ok {result['ok']}", flush=True)
        return 0
    print(f"RESULT fail {result.get('fail', 'no result')}", flush=True)
    return 1


if __name__ == "__main__":
    sys.exit(main())
