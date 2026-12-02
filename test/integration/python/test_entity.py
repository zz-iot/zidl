"""Integration test for the Python abi3 C extension entity bridge.

Mirrors test/integration/java/EntityTest.java and adds foreign pthread callback
delivery and listener GC-release verification.
"""
from __future__ import annotations

import gc
import sys
import threading
import weakref

import entity
from entity import Widgets
import _entity_py


def check(cond: bool, msg: str) -> None:
    if not cond:
        raise AssertionError(f"FAIL: {msg}")


def check_reused_address(factory: Widgets.Factory) -> None:
    gear = factory.create_gear(12)
    check(isinstance(gear, Widgets.Gear), "create_gear returns a Gear")
    check(gear.get_teeth() == 12, "gear.get_teeth() returns 12")
    check(factory.current_part() is gear, "current_part() returns the cached Gear")

    factory.forget_part(gear)
    spring = factory.create_spring(5)
    check(isinstance(spring, Widgets.Spring),
          f"spring at deleted gear's address is Spring, not {type(spring)}")
    check(spring.get_rate() == 5, "spring.get_rate() returns 5")
    check(factory.current_part() is spring, "current_part() returns the cached Spring")
    check(gear is not None, "keep gear reachable")


def check_retired(factory: Widgets.Factory) -> None:
    gear = factory.create_gear(30)
    assert gear is not None
    turns = _entity_py.test_get_turns()
    check(gear.turn() == 0 and _entity_py.test_get_turns() == turns + 1,
          "live gear.turn() reaches native side")

    callbacks: list[object] = []

    class MyListener(Widgets.PartListener):
        def on_part(self, part: Widgets.Gear | None) -> None:
            callbacks.append(part)

    listener = MyListener()
    listener_ref = weakref.ref(listener)
    factory.set_listener(listener)
    factory.fire_part()
    check(len(callbacks) == 1, "live callback delivered")
    check(callbacks[0] is gear, "live callback reuses cached Gear wrapper")

    # Background pthread callback delivery with PyGILState_Ensure.
    bg_threads: list[int] = []

    class BgListener(Widgets.PartListener):
        def on_part(self, part: Widgets.Gear | None) -> None:
            bg_threads.append(threading.get_ident())
            callbacks.append(part)

    bg_listener = BgListener()
    factory.set_listener(bg_listener)
    # Replacing listener releases the previous listener's C reference.
    del listener
    gc.collect()
    check(listener_ref() is None, "replacing listener releases old Python listener ref")

    _entity_py.test_fire_part_from_thread()
    check(len(callbacks) == 2, "background pthread callback delivered")
    check(callbacks[1] is gear, "background pthread callback reuses cached Gear wrapper")
    check(bg_threads[0] != threading.get_ident(), "callback ran on background pthread")

    # Retire gear via handle-retire hook and verify late callbacks are skipped.
    factory.delete_part(gear)
    factory.fire_part()
    check(len(callbacks) == 2, "late callback for retired handle is skipped")
    factory.set_listener(None)

    check(gear.turn() == Widgets.ALREADY_DELETED,
          "retired gear.turn() returns @retired_result value (9)")
    check(_entity_py.test_get_turns() == turns + 1,
          "retired gear.turn() did not reach native side")
    check(gear.get_teeth() == 0, "retired gear.get_teeth() returns 0")
    check(factory.current_part() is None,
          "late lookup returns None while retired storage is alive")

    again = factory.create_gear(31)
    assert again is not None
    check(again is not gear, "freed address gets a fresh wrapper")
    check(again.get_teeth() == 31, "fresh wrapper reaches new gear")
    check(factory.current_part() is again, "new gear keeps its own identity")

    # Dead wrapper eviction from _IDENTITY_CACHE on GC.
    before_keys = len(entity._IDENTITY_CACHE)
    tmp_widget = factory.create_widget(777)
    assert tmp_widget is not None
    check(len(entity._IDENTITY_CACHE) == before_keys + 1, "widget added to _IDENTITY_CACHE")
    tmp_ref = weakref.ref(tmp_widget)
    del tmp_widget
    gc.collect()
    check(tmp_ref() is None, "tmp_widget collected")
    check(len(entity._IDENTITY_CACHE) == before_keys, "_IDENTITY_CACHE evicted dead weakref")


def check_callback_errors(factory: Widgets.Factory) -> None:
    gear = factory.create_gear(99)
    assert gear is not None

    # 1) Throwing listener -> reason 1 reported, exception swallowed.
    thrown_before = _entity_py.test_get_listener_failures(1)
    calls = [0]

    class ThrowingListener(Widgets.PartListener):
        def on_part(self, part: Widgets.Gear | None) -> None:
            calls[0] += 1
            raise RuntimeError("boom in listener")

    factory.set_listener(ThrowingListener())
    factory.fire_part()
    check(calls[0] == 1, "throwing listener was invoked")
    check(_entity_py.test_get_listener_failures(1) == thrown_before + 1,
          "throwing listener reported reason 1")

    # 2) Listener missing expected method -> reason 2 reported.
    arg_before = _entity_py.test_get_listener_failures(2)

    class BrokenListener:
        pass

    factory.set_listener(BrokenListener())  # type: ignore[arg-type]
    factory.fire_part()
    check(_entity_py.test_get_listener_failures(2) == arg_before + 1,
          "missing callback method reported reason 2")

    factory.set_listener(None)


def main() -> int:
    print("Python abi3 entity integration test:")
    factory = entity._box_pair(_entity_py.test_get_factory())
    check(isinstance(factory, Widgets.Factory), "bootstrapped Factory")

    check_callback_errors(factory)

    w = factory.create_widget(42)
    check(isinstance(w, Widgets.Widget), "create_widget returns Widget")
    assert w is not None
    check(w.get_value() == 42, "widget.get_value() == 42")

    w2 = factory.create_widget(7)
    assert w2 is not None
    check(w.get_value() == 42, "first widget unaffected")
    check(w2.get_value() == 7, "second widget == 7")
    check(factory.get_widget_value(w) == 42, "unboxing Widget param works")

    check_reused_address(factory)
    check_retired(factory)

    print("All Python abi3 entity integration tests passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
