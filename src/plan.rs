//! What to change so the surfaces we hold match the monitors that exist.

use std::collections::BTreeSet;

/// The difference between the monitors that exist and the surfaces held.
#[derive(Debug, PartialEq, Eq)]
pub struct Plan<K> {
    /// Monitors that have no surface yet.
    pub add: BTreeSet<K>,
    /// Surfaces whose monitor is gone.
    pub drop: BTreeSet<K>,
}

impl<K: Ord + Clone> Plan<K> {
    pub fn between(live: &BTreeSet<K>, held: &BTreeSet<K>) -> Self {
        Self {
            add: live.difference(held).cloned().collect(),
            drop: held.difference(live).cloned().collect(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn plan<const L: usize, const H: usize>(
        live: [&'static str; L],
        held: [&'static str; H],
    ) -> (Vec<&'static str>, Vec<&'static str>) {
        let Plan { add, drop } = Plan::between(&live.into(), &held.into());
        (add.into_iter().collect(), drop.into_iter().collect())
    }

    #[test]
    fn a_new_monitor_gets_a_surface() {
        assert_eq!(plan(["DP-1"], []), (vec!["DP-1"], vec![]));
    }

    #[test]
    fn a_covered_monitor_is_left_alone() {
        assert_eq!(plan(["DP-1"], ["DP-1"]), (vec![], vec![]));
    }

    #[test]
    fn a_vanished_monitor_loses_its_surface() {
        assert_eq!(plan([], ["DP-1"]), (vec![], vec!["DP-1"]));
    }

    #[test]
    fn a_second_monitor_does_not_disturb_the_first() {
        assert_eq!(
            plan(["DP-1", "HDMI-A-1"], ["DP-1"]),
            (vec!["HDMI-A-1"], vec![])
        );
    }

    #[test]
    fn a_swapped_monitor_is_one_add_and_one_drop() {
        assert_eq!(
            plan(["HDMI-A-1"], ["DP-1"]),
            (vec!["HDMI-A-1"], vec!["DP-1"])
        );
    }
}
