//! When a backend that stopped by itself is started again, and on which port.
//!
//! On the same port, the open page finds the new backend by itself: the open note
//! stays open and the person stays signed in.

use std::time::{Duration, Instant};

/// At most this many restarts in `PERIOD`. A backend that stops more often has a
/// problem that starting it again does not solve.
const LIMIT: usize = 3;
const PERIOD: Duration = Duration::from_secs(5 * 60);

#[derive(Default)]
pub struct Restarts {
    times: Vec<Instant>,
    /// A backend of this window was ready before.
    ran: bool,
}

impl Restarts {
    /// The backend ended at `now`; it had said "ready" on `port`, or never. Returns
    /// the port to ask for (0 for any free one), or `None` to give up.
    pub fn next(&mut self, now: Instant, port: Option<u16>) -> Option<u16> {
        self.ran |= port.is_some();
        self.times.retain(|&time| now - time < PERIOD);
        if !self.ran || self.times.len() >= LIMIT {
            return None;
        }
        self.times.push(now);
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
        assert_eq!(restarts.next(Instant::now(), Some(4100)), Some(4100));
    }

    #[test]
    fn a_backend_that_never_ran_does_not_start_again() {
        let mut restarts = Restarts::default();
        assert_eq!(restarts.next(Instant::now(), None), None);
    }

    #[test]
    fn when_the_port_does_not_work_any_port_is_tried() {
        let mut restarts = Restarts::default();
        let now = Instant::now();
        assert_eq!(restarts.next(now, Some(4100)), Some(4100));
        assert_eq!(restarts.next(now, None), Some(0));
        assert_eq!(restarts.next(now, Some(4200)), Some(4200));
    }

    #[test]
    fn it_gives_up_when_the_backend_keeps_stopping() {
        let mut restarts = Restarts::default();
        let start = Instant::now();
        let minute = Duration::from_secs(60);
        for n in 0..3 {
            assert_eq!(restarts.next(start + n * minute, Some(4100)), Some(4100));
        }
        assert_eq!(restarts.next(start + 3 * minute, Some(4100)), None);
        // The first of the three is now more than five minutes ago.
        assert_eq!(restarts.next(start + 6 * minute, Some(4100)), Some(4100));
    }
}
