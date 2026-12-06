//! Compiled-and-linked Rust C-ABI entity, handle-retirement, address-reuse,
//! foreign-thread callback, and panic-containment integration test.

use core::ffi::c_void;
use std::sync::atomic::{AtomicBool, AtomicI32, Ordering};
use std::sync::Arc;

use entity::Widgets::{Factory, Gear, Part, PartListener, ALREADY_DELETED};

extern "C" {
    fn test_get_factory() -> *mut c_void;
    fn test_get_turns() -> i32;
    fn test_get_listener_failures(reason: i32) -> i32;
    fn test_fire_part_from_thread() -> i32;
}

struct RecordingListener {
    seen_teeth: Arc<AtomicI32>,
    dropped: Arc<AtomicBool>,
    should_panic: bool,
    panic_on_drop: bool,
}

impl Drop for RecordingListener {
    fn drop(&mut self) {
        self.dropped.store(true, Ordering::SeqCst);
        if self.panic_on_drop {
            panic!("intentional Rust listener Drop panic");
        }
    }
}

impl PartListener for RecordingListener {
    fn on_part(&self, part: Option<Gear>) {
        if self.should_panic {
            panic!("intentional Rust listener panic");
        }
        let g = part.expect("expected live gear");
        self.seen_teeth.store(g.get_teeth(), Ordering::SeqCst);
    }
}

fn main() {
    let factory = unsafe { Factory::from_raw_handle(test_get_factory()) }.expect("factory");

    // 1. Widget creation, boxing, unboxing, and method dispatch
    let w = factory.create_widget(42).expect("widget");
    assert_eq!(w.get_value(), 42);
    assert_eq!(factory.get_widget_value(&w), 42);

    // 2. @shared_c_abi_box upcast identity & subtype passing via PartHandle
    let gear = factory.create_gear(24).expect("gear");
    assert_eq!(gear.get_teeth(), 24);
    assert_eq!(gear.turn(), 0);
    assert_eq!(unsafe { test_get_turns() }, 1);

    let as_part: Part = gear.as_Part().expect("gear as Part");
    let current = factory.current_part().expect("current part");
    assert_eq!(as_part, current);
    assert_eq!(as_part.get_id(), gear.get_id());

    // 3. Listener callback from a foreign native thread + per-registration drop
    let seen = Arc::new(AtomicI32::new(0));
    let dropped = Arc::new(AtomicBool::new(false));
    let listener = Arc::new(RecordingListener {
        seen_teeth: Arc::clone(&seen),
        dropped: Arc::clone(&dropped),
        should_panic: false,
        panic_on_drop: false,
    });
    factory.set_listener(Some(listener));
    assert_eq!(unsafe { test_fire_part_from_thread() }, 0);
    assert_eq!(seen.load(Ordering::SeqCst), 24);
    assert!(!dropped.load(Ordering::SeqCst));

    // Replacing listener with a panicking one must drop the old registration AND
    // contain the Rust panic without unwinding across extern "C".
    let panic_dropped = Arc::new(AtomicBool::new(false));
    let panic_listener = Arc::new(RecordingListener {
        seen_teeth: Arc::clone(&seen),
        dropped: Arc::clone(&panic_dropped),
        should_panic: true,
        panic_on_drop: false,
    });
    factory.set_listener(Some(panic_listener));
    assert!(dropped.load(Ordering::SeqCst), "old listener registration must be released");

    assert_eq!(unsafe { test_get_listener_failures(1) }, 0);
    factory.fire_part();
    assert_eq!(unsafe { test_get_listener_failures(1) }, 1);

    // Clearing listener releases the registration cleanly
    factory.set_listener(None);
    assert!(panic_dropped.load(Ordering::SeqCst));

    // Listener whose Drop panics must also be contained inside release_* without aborting.
    let drop_panic_dropped = Arc::new(AtomicBool::new(false));
    let drop_panic_listener = Arc::new(RecordingListener {
        seen_teeth: Arc::clone(&seen),
        dropped: Arc::clone(&drop_panic_dropped),
        should_panic: false,
        panic_on_drop: true,
    });
    factory.set_listener(Some(drop_panic_listener));
    factory.set_listener(None);
    assert!(drop_panic_dropped.load(Ordering::SeqCst));
    assert_eq!(unsafe { test_get_listener_failures(1) }, 2);

    // 4. Handle retirement & address-reuse safety:
    // delete_part(&gear) retires gear; create_spring() reuses the EXACT same C address.
    // The old `gear` wrapper must remain retired and return ALREADY_DELETED without calling turn().
    factory.delete_part(&gear);
    assert!(gear.is_retired());
    assert!(as_part.is_retired());

    let spring = factory.create_spring(88).expect("spring");
    assert!(!spring.is_retired());
    assert_eq!(spring.get_rate(), 88);

    // Old `gear` must NOT reach the reused address!
    assert_eq!(gear.turn(), ALREADY_DELETED);
    assert_eq!(unsafe { test_get_turns() }, 1);

    println!("Rust C-ABI entity integration test: all checks passed");
}
