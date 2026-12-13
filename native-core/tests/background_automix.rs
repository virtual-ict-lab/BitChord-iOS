use native_core::analyzer::rank_candidate_indices;
use std::cell::Cell;

// In a separate test process because iOS lifecycle state applies to every planner.
#[test]
fn locking_during_ranking_stops_the_batch_without_caching_partial_analysis() {
    let paths = vec!["candidate-1".to_string(), "candidate-2".to_string()];
    let calls = Cell::new(0);
    let rank = || {
        rank_candidate_indices(
            "outgoing",
            &paths,
            "",
            &[],
            6.0,
            false,
            |path, _, _, _| {
                if path == "outgoing" {
                    calls.set(calls.get() + 1);
                    if calls.get() == 1 {
                        native_core::set_automix_analysis_suspended(true);
                    }
                }
                None
            },
            |_| 180.0,
        )
    };
    assert!(rank().is_empty());
    assert_eq!(calls.get(), 1);
    assert!(rank().is_empty());
    assert_eq!(calls.get(), 1);
    native_core::set_automix_analysis_suspended(false);
    assert_eq!(rank().len(), paths.len());
    assert!(calls.get() > 1, "interrupted analysis was cached");
}
