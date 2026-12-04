from tunaos_media_writer.modes import Mode, Modes


def test_starts_on_the_start_page():
    assert Modes().mode is Mode.START


def test_set_tells_every_listener_in_order():
    modes = Modes()
    seen = []
    modes.connect(lambda m: seen.append(("first", m)))
    modes.connect(lambda m: seen.append(("second", m)))
    modes.set(Mode.MIGRATE)
    assert modes.mode is Mode.MIGRATE
    assert seen == [("first", Mode.MIGRATE), ("second", Mode.MIGRATE)]


def test_setting_the_current_mode_is_silent():
    modes = Modes()
    seen = []
    modes.connect(seen.append)
    modes.set(Mode.START)
    modes.set(Mode.WRITE)
    modes.set(Mode.WRITE)
    assert seen == [Mode.WRITE]


def test_a_listener_may_connect_another_during_a_change():
    modes = Modes()
    late = []

    def first(_mode):
        modes.connect(late.append)

    modes.connect(first)
    modes.set(Mode.WRITE)
    assert late == []  # the new listener missed the change that added it
    modes.set(Mode.START)
    assert late == [Mode.START]
