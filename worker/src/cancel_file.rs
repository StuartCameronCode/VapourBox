//! Cancelling a job by a file the app creates (task #148).
//!
//! On Windows the app can't signal the worker (it has no console to send
//! Ctrl+C to), and `taskkill /F` ends the encoder before it can finish the
//! partial output, so the app creates the file named by `--cancel-file`
//! first and forces the tree only if the worker outstays its grace. The app
//! does the same on macOS and Linux, beside its SIGTERM.

use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::Duration;

/// How often the watcher looks for the file. Well under the executor's
/// 500 ms progress poll, which is where the flag is acted on.
pub const POLL_INTERVAL: Duration = Duration::from_millis(100);

/// Whether the cancel file asks for a cancel: it exists.
pub fn requested(path: &std::path::Path) -> bool {
    path.exists()
}

/// Set `cancelled` once `path` exists. The thread lives as long as the
/// process; it stops polling once it has fired.
pub fn watch(path: PathBuf, cancelled: Arc<AtomicBool>) {
    thread::spawn(move || loop {
        if requested(&path) {
            cancelled.store(true, Ordering::SeqCst);
            return;
        }
        thread::sleep(POLL_INTERVAL);
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Instant;

    #[test]
    fn the_flag_is_set_once_the_file_appears() {
        let dir = std::env::temp_dir().join(format!(
            "vapourbox_cancel_file_test_{}",
            std::process::id()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("job.cancel");
        let _ = std::fs::remove_file(&file);

        let flag = Arc::new(AtomicBool::new(false));
        watch(file.clone(), flag.clone());
        thread::sleep(POLL_INTERVAL * 3);
        assert!(!flag.load(Ordering::SeqCst), "no file, no cancel");

        std::fs::write(&file, b"").unwrap();
        let start = Instant::now();
        while !flag.load(Ordering::SeqCst) && start.elapsed() < Duration::from_secs(5) {
            thread::sleep(Duration::from_millis(10));
        }
        assert!(flag.load(Ordering::SeqCst), "the file must cancel the job");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
