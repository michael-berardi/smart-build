// The operating-system layer (c/native.c): locks, private files, machine facts, signals and running a command.

extern "C" {
    #[axiom] pub fn sb_last_error() -> String;
    #[axiom] pub fn sb_now() -> f64;
    #[axiom] pub fn sb_mono() -> f64;
    #[axiom] pub fn sb_now_ns() -> i64;
    #[axiom] pub fn sb_pid() -> i64;
    #[axiom] pub fn sb_isatty(fd: i64) -> bool;
    #[axiom] pub fn sb_sleep_ms(ms: i64);
    #[axiom] pub fn sb_random_hex() -> String;
    #[axiom] pub fn sb_try_lock(path: String) -> i64;
    #[axiom] pub fn sb_unlock(fd: i64);
    #[axiom] pub fn sb_is_locked(path: String) -> bool;
    #[axiom] pub fn sb_seq_open(path: String) -> i64;
    #[axiom] pub fn sb_seq_read(fd: i64) -> i64;
    #[axiom] pub fn sb_seq_write_close(fd: i64, value: i64) -> bool;
    #[axiom] pub fn sb_write_private(path: String, text: String) -> bool;
    #[axiom] pub fn sb_append_private(path: String, text: String) -> bool;
    #[axiom] pub fn sb_unlink(path: String);
    #[axiom] pub fn sb_mtime_ns(path: String) -> i64;
    #[axiom] pub fn sb_mkdir_private(path: String) -> i64;
    #[axiom] pub fn sb_mkdir_new(path: String) -> bool;
    #[axiom] pub fn sb_lock_stem(name: String) -> String;
    #[axiom] pub fn sb_begin();
    #[axiom] pub fn sb_unreplaced() -> bool;
    #[axiom] pub fn sb_readable(text: String) -> String;
    #[axiom] pub fn sb_json_readable(text: String) -> String;
    #[axiom] pub fn sb_dir_trust(path: String) -> i64;
    #[axiom] pub fn sb_mode(path: String) -> i64;
    #[axiom] pub fn sb_real_directory(path: String) -> String;
    #[axiom] pub fn sb_replay(path: String, offset: i64, sink: i64) -> i64;
    #[axiom] pub fn sb_cpus() -> i64;
    #[axiom] pub fn sb_total_memory() -> i64;
    #[axiom] pub fn sb_available_memory() -> i64;
    #[axiom] pub fn sb_catch_signals();
    #[axiom] pub fn sb_hold_signals(on: bool);
    #[axiom] pub fn sb_interrupted() -> i64;
    #[axiom] pub fn sb_die_by(sig: i64);
    #[axiom] pub fn sb_arg(value: String);
    #[axiom] pub fn sb_setenv(name: String, value: String, overwrite: bool);
    #[axiom] pub fn sb_run(cwd: String, timeout: f64, grace: f64, out_log: String, err_log: String) -> bool;
    #[axiom] pub fn sb_show_rest(deadline: f64) -> i64;
    #[axiom] pub fn sb_out_exit() -> i64;
    #[axiom] pub fn sb_out_signal() -> i64;
    #[axiom] pub fn sb_out_child_signal() -> i64;
    #[axiom] pub fn sb_out_timed_out() -> bool;
    #[axiom] pub fn sb_out_log_failed() -> bool;
    #[axiom] pub fn sb_note(text: String);
    #[axiom] pub fn sb_note_until(text: String, deadline: f64) -> i64;
    #[axiom] pub fn sb_out_duration() -> f64;
    #[axiom] pub fn sb_json_ascii(text: String) -> String;
    #[axiom] pub fn sb_before(a: String, b: String) -> bool;
    #[axiom] pub fn sb_fixed(value: f64, places: i64) -> String;
    #[axiom] pub fn sb_general(value: f64) -> String;
    #[axiom] pub fn sb_self_path() -> String;
    #[axiom] pub fn sb_detach(path: String, word: String);
    #[axiom] pub fn sb_run_script(script: String, log: String) -> i64;
    #[axiom] pub fn sb_rename(from: String, to: String) -> bool;
    #[axiom] pub fn sb_relink(target: String, path: String) -> bool;
    #[axiom] pub fn sb_trim(path: String, limit: i64);
    #[axiom] pub fn sb_clip(text: String, width: i64) -> String;
}

pub fn last_error() -> String { unsafe { sb_last_error() } }
pub fn now() -> f64 { unsafe { sb_now() } }
pub fn mono() -> f64 { unsafe { sb_mono() } }
pub fn now_ns() -> i64 { unsafe { sb_now_ns() } }
pub fn pid() -> i64 { unsafe { sb_pid() } }
pub fn is_tty(fd: i64) -> bool { unsafe { sb_isatty(fd) } }
pub fn sleep_ms(ms: i64) { unsafe { sb_sleep_ms(ms); } }
pub fn random_hex() -> String { unsafe { sb_random_hex() } }
pub fn try_lock(path: String) -> i64 { unsafe { sb_try_lock(path) } }
pub fn unlock(fd: i64) { unsafe { sb_unlock(fd); } }
pub fn is_locked(path: String) -> bool { unsafe { sb_is_locked(path) } }
pub fn seq_open(path: String) -> i64 { unsafe { sb_seq_open(path) } }
pub fn seq_read(fd: i64) -> i64 { unsafe { sb_seq_read(fd) } }
pub fn seq_write_close(fd: i64, value: i64) -> bool { unsafe { sb_seq_write_close(fd, value) } }
pub fn write_private(path: String, text: String) -> bool { unsafe { sb_write_private(path, text) } }
pub fn append_private(path: String, text: String) -> bool { unsafe { sb_append_private(path, text) } }
pub fn unlink(path: String) { unsafe { sb_unlink(path); } }
pub fn mtime_ns(path: String) -> i64 { unsafe { sb_mtime_ns(path) } }
pub fn mkdir_private(path: String) -> i64 { unsafe { sb_mkdir_private(path) } }
pub fn mkdir_new(path: String) -> bool { unsafe { sb_mkdir_new(path) } }
pub fn lock_stem(name: String) -> String { unsafe { sb_lock_stem(name) } }
pub fn begin() { unsafe { sb_begin(); } }
pub fn unreplaced() -> bool { unsafe { sb_unreplaced() } }
pub fn readable(text: String) -> String { unsafe { sb_readable(text) } }
pub fn json_readable(text: String) -> String { unsafe { sb_json_readable(text) } }
pub fn dir_trust(path: String) -> i64 { unsafe { sb_dir_trust(path) } }
pub fn mode(path: String) -> i64 { unsafe { sb_mode(path) } }
pub fn real_directory(path: String) -> String { unsafe { sb_real_directory(path) } }
pub fn replay(path: String, offset: i64, sink: i64) -> i64 { unsafe { sb_replay(path, offset, sink) } }
pub fn cpus() -> i64 { unsafe { sb_cpus() } }
pub fn total_memory() -> i64 { unsafe { sb_total_memory() } }
pub fn available_memory() -> i64 { unsafe { sb_available_memory() } }
pub fn catch_signals() { unsafe { sb_catch_signals(); } }
pub fn hold_signals(on: bool) { unsafe { sb_hold_signals(on); } }
pub fn interrupted() -> i64 { unsafe { sb_interrupted() } }
pub fn die_by(sig: i64) { unsafe { sb_die_by(sig); } }
pub fn push_arg(value: String) { unsafe { sb_arg(value); } }
pub fn setenv(name: String, value: String, overwrite: bool) { unsafe { sb_setenv(name, value, overwrite); } }
pub fn run(cwd: String, timeout: f64, grace: f64, out_log: String, err_log: String) -> bool { unsafe { sb_run(cwd, timeout, grace, out_log, err_log) } }
pub fn show_rest(deadline: f64) -> i64 { unsafe { sb_show_rest(deadline) } }
pub fn out_exit() -> i64 { unsafe { sb_out_exit() } }
pub fn out_signal() -> i64 { unsafe { sb_out_signal() } }
pub fn out_child_signal() -> i64 { unsafe { sb_out_child_signal() } }
pub fn out_timed_out() -> bool { unsafe { sb_out_timed_out() } }
pub fn out_log_failed() -> bool { unsafe { sb_out_log_failed() } }
/// A line on stderr. A reader that has stopped reading does not hold it up for more than half a second.
pub fn note_until(line: String, deadline: f64) -> i64 { unsafe { sb_note_until(format!("{}\n", line), deadline) } }
pub fn note(line: String) { unsafe { sb_note(format!("{}\n", line)); } }
pub fn out_duration() -> f64 { unsafe { sb_out_duration() } }
pub fn quote(text: String) -> String { unsafe { sb_json_ascii(text) } }
pub fn before(a: String, b: String) -> bool { unsafe { sb_before(a, b) } }
pub fn fixed(value: f64, places: i64) -> String { unsafe { sb_fixed(value, places) } }
pub fn self_path() -> String { unsafe { sb_self_path() } }
pub fn detach(path: String, word: String) { unsafe { sb_detach(path, word); } }
pub fn run_script(script: String, log: String) -> i64 { unsafe { sb_run_script(script, log) } }
pub fn rename_file(from: String, to: String) -> bool { unsafe { sb_rename(from, to) } }
pub fn relink(target: String, path: String) -> bool { unsafe { sb_relink(target, path) } }
pub fn trim_file(path: String, limit: i64) { unsafe { sb_trim(path, limit); } }
pub fn clip(text: String, width: i64) -> String { unsafe { sb_clip(text, width) } }
pub fn general(value: f64) -> String { unsafe { sb_general(value) } }

pub fn env(name: String) -> String { match std::env::var(name) { Some(v) => v, None => "" } }

pub fn quote_all(items: Vec<String>) -> String {
    let mut parts: Vec<String> = Vec::new();
    let mut i: usize = 0;
    while i < items.len() { parts.push(quote(items[i].clone())); i = i + 1; }
    format!("[{}]", parts.join(", "))
}
