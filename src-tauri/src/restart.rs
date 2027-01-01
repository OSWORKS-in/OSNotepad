//! How often a part that stopped by itself is started again: the backend, the page
//! (page.rs) and the window itself (watch.rs).
//!
//! A backend starts again on the same port, so the open page finds it by itself: the
//! open note stays open and the person stays signed in.

use std::time::{Duration, SystemTime, UNIX_EPOCH};

/// At most this many restarts in `PERIOD`. What stops more often has a problem that
/// starting it again does not solve.
const LIMIT: usize = 3;
const PERIOD: Duration = Duration::from_secs(5 * 60);

/// The restarts of one part.
#[derive(Default)]
pub struct Limit {
    times: Vec<SystemTime>,
}

impl Limit {
    /// The part stopped at `now`. May it start again?
    pub fn allow(&mut self, now: SystemTime) -> bool {
        // A time in the future was written before the clock was set back.
        self.times
            .retain(|&time| now.duration_since(time).is_ok_and(|age| age < PERIOD));
        if self.times.len() >= LIMIT {
            return false;
        }
        self.times.push(now);
        true
    }

    /// The times as text, for the command line of another process.
    pub fn to_text(&self) -> String {
        let seconds =
            |time: &SystemTime| time.duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs());
        let times: Vec<_> = self.times.iter().map(|t| seconds(t).to_string()).collect();
        times.join(",")
    }

    /// Reads `to_text` again. What is not a time is left out.
    pub fn from_text(text: &str) -> Self {
        let times = text.split(',').filter_map(|time| {
            let seconds = Duration::from_secs(time.parse().ok()?);
            UNIX_EPOCH.checked_add(seconds)
        });
        Self {
            times: times.collect(),
        }
    }
}

/// The restarts of the backend, with the port for each.
#[derive(Default)]
pub struct Restarts {
    limit: Limit,
    /// A backend of this window was ready before.
    ran: bool,
}

impl Restarts {
    /// The backend ended at `now`; it had said "ready" on `port`, or never. Returns
    /// the port to ask for (0 for any free one), or `None` to give up.
    pub fn next(&mut self, now: SystemTime, port: Option<u16>) -> Option<u16> {
        self.ran |= port.is_some();
        if !self.ran || !self.limit.allow(now) {
            return None;
        }
        // Not ready after a restart: the port may belong to another program now.
        Some(port.unwrap_or(0))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_backend_that_ran_starts_again_on_its_port() {
        let mut restarts = Restarts::default();
        assert_eq!(restarts.next(SystemTime::now(), Some(4100)), Some(4100));
    }

    #[test]
    fn a_backend_that_never_ran_does_not_start_again() {
        let mut restarts = Restarts::default();
        assert_eq!(restarts.next(SystemTime::now(), None), None);
    }

    #[test]
    fn when_the_port_does_not_work_any_port_is_tried() {
        let mut restarts = Restarts::default();
        let now = SystemTime::now();
        assert_eq!(restarts.next(now, Some(4100)), Some(4100));
        assert_eq!(restarts.next(now, None), Some(0));
        assert_eq!(restarts.next(now, Some(4200)), Some(4200));
    }

    #[test]
    fn it_gives_up_when_the_backend_keeps_stopping() {
        let mut restarts = Restarts::default();
        let start = SystemTime::now();
        let minute = Duration::from_secs(60);
        for n in 0..3 {
            assert_eq!(restarts.next(start + n * minute, Some(4100)), Some(4100));
        }
        assert_eq!(restarts.next(start + 3 * minute, Some(4100)), None);
        // The first of the three is now more than five minutes ago.
        assert_eq!(restarts.next(start + 6 * minute, Some(4100)), Some(4100));
    }

    #[test]
    fn the_times_go_to_another_process_and_back() {
        let now = UNIX_EPOCH + Duration::from_secs(1_800_000_000);
        let mut limit = Limit::default();
        assert_eq!(limit.to_text(), "");
        assert!(limit.allow(now));
        assert!(limit.allow(now + Duration::from_secs(9)));
        assert_eq!(limit.to_text(), "1800000000,1800000009");

        let mut limit = Limit::from_text(&limit.to_text());
        assert!(limit.allow(now + Duration::from_secs(20)));
        assert!(!limit.allow(now + Duration::from_secs(30)));
    }

    #[test]
    fn unusable_times_are_left_out() {
        for text in ["", "x", ",,", "-1", "99999999999999999999"] {
            assert_eq!(Limit::from_text(text).to_text(), "", "{text}");
        }
    }

    #[test]
    fn a_clock_that_was_set_back_does_not_count() {
        let now = UNIX_EPOCH + Duration::from_secs(1_800_000_000);
        let mut limit = Limit::from_text("1900000000,1900000000,1900000000");
        assert!(limit.allow(now));
        assert_eq!(limit.to_text(), "1800000000");
    }
}
