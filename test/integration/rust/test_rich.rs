//! Compiled-and-linked Rust C-ABI rich marshaling, @standalone lifecycle,
//! callback, and C-vs-Rust sizeof/offsetof layout-probe test.

use core::mem::{offset_of, size_of};
use std::sync::{Arc, Mutex};

use rich::Rich::{Config, DataListener, Extra, Flags, Mode, ScalarPair, Session, RC_ALREADY_DELETED, RC_OK};
use rich::__zidl_ffi::{C_Rich_Config, C_Rich_DataListener, C_Rich_Extra};

#[repr(C)]
#[derive(Default)]
struct RichLayoutMetrics {
    sz_config: usize,
    off_config_name: usize,
    off_config_threads: usize,
    off_config_run_mode: usize,
    off_config_token: usize,

    sz_extra: usize,
    off_extra_present: usize,
    off_extra_ch: usize,
    off_extra_wch: usize,
    off_extra_wmsg: usize,
    off_extra_matrix: usize,
    off_extra_nested_mat: usize,
    off_extra_raw4: usize,
    off_extra_perm_flags: usize,
    off_extra_opt_num: usize,

    sz_listener: usize,
    off_listener_data: usize,
    off_listener_on_longs: usize,
    off_listener_release: usize,
    off_listener_identity: usize,
    off_listener_retain: usize,
}

extern "C" {
    fn rich_probe_c_layout(out: *mut RichLayoutMetrics);
}

struct CaptureDataListener {
    received: Arc<Mutex<Vec<(Vec<i32>, Config)>>>,
}

impl DataListener for CaptureDataListener {
    fn on_longs(&self, vals: Vec<i32>, cfg: Config) {
        self.received.lock().unwrap().push((vals, cfg));
    }
}

fn check_c_abi_layout() {
    let mut c = RichLayoutMetrics::default();
    unsafe { rich_probe_c_layout(&mut c) };

    assert_eq!(size_of::<C_Rich_Config>(), c.sz_config);
    assert_eq!(offset_of!(C_Rich_Config, name), c.off_config_name);
    assert_eq!(offset_of!(C_Rich_Config, threads), c.off_config_threads);
    assert_eq!(offset_of!(C_Rich_Config, run_mode), c.off_config_run_mode);
    assert_eq!(offset_of!(C_Rich_Config, token), c.off_config_token);

    assert_eq!(size_of::<C_Rich_Extra>(), c.sz_extra);
    assert_eq!(offset_of!(C_Rich_Extra, _present), c.off_extra_present);
    assert_eq!(offset_of!(C_Rich_Extra, ch), c.off_extra_ch);
    assert_eq!(offset_of!(C_Rich_Extra, wch), c.off_extra_wch);
    assert_eq!(offset_of!(C_Rich_Extra, wmsg), c.off_extra_wmsg);
    assert_eq!(offset_of!(C_Rich_Extra, matrix), c.off_extra_matrix);
    assert_eq!(offset_of!(C_Rich_Extra, nested_mat), c.off_extra_nested_mat);
    assert_eq!(offset_of!(C_Rich_Extra, raw4), c.off_extra_raw4);
    assert_eq!(offset_of!(C_Rich_Extra, perm_flags), c.off_extra_perm_flags);
    assert_eq!(offset_of!(C_Rich_Extra, opt_num), c.off_extra_opt_num);

    assert_eq!(size_of::<C_Rich_DataListener>(), c.sz_listener);
    assert_eq!(offset_of!(C_Rich_DataListener, listener_data), c.off_listener_data);
    assert_eq!(offset_of!(C_Rich_DataListener, on_longs), c.off_listener_on_longs);
    assert_eq!(offset_of!(C_Rich_DataListener, release_listener_data), c.off_listener_release);
    assert_eq!(offset_of!(C_Rich_DataListener, listener_identity), c.off_listener_identity);
    assert_eq!(offset_of!(C_Rich_DataListener, retain_listener_data), c.off_listener_retain);
}

fn main() {
    // 1. Exact C-vs-Rust sizeof/offsetof ABI layout verification
    check_c_abi_layout();

    // Bitmask values sit at their @position, else just after the one before.
    assert_eq!(
        [Flags::FLAG_A.bits(), Flags::FLAG_B.bits(), Flags::FLAG_C.bits(), Flags::FLAG_D.bits()],
        [1, 1 << 1, 1 << 9, 1 << 10]
    );

    // 2. @standalone create / active_count / get_config / set_config
    assert_eq!(Session::active_count(), 0);
    let cfg = Config {
        name: "rust-session".into(),
        threads: 4,
        run_mode: Mode::MODE_ACTIVE,
        token: vec![0xDE, 0xAD, 0xBE, 0xEF],
    };
    let s = Session::create(&cfg).expect("session");
    assert_eq!(Session::active_count(), 1);

    let mut got_cfg = Config::default();
    assert_eq!(s.get_config(&mut got_cfg), RC_OK);
    assert_eq!(got_cfg, cfg);

    // 3. Sequence in/out/inout & scalar inout + string out
    let mut reversed = Vec::new();
    let input_strings = vec!["one".to_string(), "two".to_string(), "three".to_string()];
    assert_eq!(s.echo_strings(&input_strings, &mut reversed), RC_OK);
    assert_eq!(reversed, vec!["three", "two", "one"]);

    let mut nums = vec![1, -5, 10];
    assert_eq!(s.double_longs(&mut nums), RC_OK);
    assert_eq!(nums, vec![2, -10, 20]);

    // 3b. Nested sequence<sequence<octet>> in/out and inout + scalar-only struct param
    let nested_in = vec![vec![0x01u8, 0x02], vec![], vec![0xAA, 0xBB, 0xCC]];
    let mut nested_out: Vec<Vec<u8>> = Vec::new();
    assert_eq!(s.echo_nested_octets(&nested_in, &mut nested_out), RC_OK);
    assert_eq!(nested_out, vec![vec![0xFEu8, 0xFD], vec![], vec![0x55, 0x44, 0x33]]);

    let mut nested_io = vec![vec![1u8, 2, 3], vec![4, 5]];
    assert_eq!(s.reverse_nested_octets(&mut nested_io), RC_OK);
    assert_eq!(nested_io, vec![vec![5u8, 4], vec![3, 2, 1]]);

    let mut pair_sum = 0;
    assert_eq!(s.sum_pair(&ScalarPair { a: 19, b: 23 }, &mut pair_sum), RC_OK);
    assert_eq!(pair_sum, 42);

    let mut counter = 7;
    let mut label = String::new();
    assert_eq!(s.bump(&mut counter, &mut label), RC_OK);
    assert_eq!(counter, 17);
    assert_eq!(label, "count=17");

    // 4. Rich struct roundtrip (char, wchar, wstring, 2D matrix, nested Mat3x2, raw4, bitmask, @optional)
    let extra_in = Extra {
        ch: b'Q',
        wch: 0x03A9,
        wmsg: "hello-Ω".into(),
        matrix: [[1, 2], [3, 4]],
        nested_mat: [[10, 20], [30, 40], [50, 60]],
        raw4: [9, 8, 7, 6],
        perm_flags: Flags::FLAG_A | Flags::FLAG_B,
        opt_num: Some(1234),
    };
    let mut extra_out = Extra::default();
    assert_eq!(s.roundtrip_extra(&extra_in, &mut extra_out), RC_OK);
    assert_eq!(extra_out.ch, extra_in.ch);
    assert_eq!(extra_out.wch, extra_in.wch);
    assert_eq!(extra_out.wmsg, extra_in.wmsg);
    assert_eq!(extra_out.matrix, [[2, 3], [4, 5]]);
    assert_eq!(extra_out.nested_mat, [[100, 200], [300, 400], [500, 600]]);
    assert_eq!(extra_out.raw4, extra_in.raw4);
    assert_eq!(extra_out.perm_flags, extra_in.perm_flags);
    assert_eq!(extra_out.opt_num, Some(1234 * 3));

    // Absent optional field roundtrip
    let mut extra_none = extra_in.clone();
    extra_none.opt_num = None;
    let mut extra_none_out = Extra::default();
    assert_eq!(s.roundtrip_extra(&extra_none, &mut extra_none_out), RC_OK);
    assert_eq!(extra_none_out.opt_num, None);

    // 5. All scalar parameter types
    assert_eq!(
        s.check_scalars(
            255,
            -32768,
            4_000_000_000,
            -9_000_000_000_000,
            18_000_000_000_000_000_000,
            0xe9,
            0x03A9,
            Flags::FLAG_A | Flags::FLAG_B
        ),
        RC_OK
    );

    // 6. Entity out / inout
    let mut cloned: Option<Session> = None;
    assert_eq!(s.clone_out(&mut cloned), RC_OK);
    let cloned = cloned.expect("cloned session");
    assert_eq!(Session::active_count(), 2);

    let mut swap_holder = Some(cloned.clone());
    assert_eq!(s.swap_inout(&mut swap_holder), RC_OK);
    let swapped = swap_holder.expect("swapped session");
    assert_eq!(swapped, s);

    // 7. Callback listener with sequence + struct args
    let received = Arc::new(Mutex::new(Vec::new()));
    let listener = Arc::new(CaptureDataListener {
        received: Arc::clone(&received),
    });
    assert_eq!(s.set_data_listener(Some(listener)), RC_OK);
    assert_eq!(s.emit_data(&vec![11, 22, 33]), RC_OK);
    {
        let log = received.lock().unwrap();
        assert_eq!(log.len(), 1);
        assert_eq!(log[0].0, vec![11, 22, 33]);
        assert_eq!(log[0].1, cfg);
    }

    // 8. @destructor retires handle and calling again returns RC_ALREADY_DELETED
    assert_eq!(s.destroy(), RC_OK);
    assert!(s.is_retired());
    assert!(swapped.is_retired());
    assert_eq!(s.destroy(), RC_ALREADY_DELETED);

    // @finalizer releases the second session
    cloned.release();
    assert!(cloned.is_retired());
    // 9. Concurrent destroy() vs live calls across threads must never race/UAF.
    for _ in 0..8 {
        let s_race = Session::create(&cfg).expect("race session");
        let s_worker = s_race.clone();
        let handle = std::thread::spawn(move || {
            let mut out = Config::default();
            loop {
                let rc = s_worker.get_config(&mut out);
                if rc == RC_ALREADY_DELETED {
                    break;
                }
                assert_eq!(rc, RC_OK);
            }
        });
        std::thread::yield_now();
        assert_eq!(s_race.destroy(), RC_OK);
        handle.join().expect("worker thread");
        assert!(s_race.is_retired());
    }
    // 10. Re-entrant destroy() from inside a synchronous listener callback on the same
    //     thread must return RC_ALREADY_DELETED immediately instead of deadlocking.
    {
        struct ReentrantDestroyListener {
            session: Session,
            result: Arc<Mutex<Option<i32>>>,
        }
        impl DataListener for ReentrantDestroyListener {
            fn on_longs(&self, _vals: Vec<i32>, _cfg: Config) {
                let rc = self.session.destroy();
                *self.result.lock().unwrap() = Some(rc);
            }
        }
        let s_re = Session::create(&cfg).expect("reentrant session");
        let res = Arc::new(Mutex::new(None));
        let l = Arc::new(ReentrantDestroyListener {
            session: s_re.clone(),
            result: Arc::clone(&res),
        });
        assert_eq!(s_re.set_data_listener(Some(l)), RC_OK);
        assert_eq!(s_re.emit_data(&vec![1, 2]), RC_OK);
        assert_eq!(*res.lock().unwrap(), Some(RC_ALREADY_DELETED));
        assert!(!s_re.is_retired());
        assert_eq!(s_re.destroy(), RC_OK);
        assert!(s_re.is_retired());
    }
    assert_eq!(Session::active_count(), 0);

    println!("Rust C-ABI rich integration test: all checks passed");
}
