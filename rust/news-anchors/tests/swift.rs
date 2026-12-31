mod common;

use telegram_news_anchors::{ModeAnchor, Rows, landing};

#[test]
fn answers_recorded_from_the_swift_of_the_app() {
    let mut count = 0;
    for line in include_str!("swift.txt").lines() {
        let (case, expected) = line.split_once(" => ").expect("a case and its answer");
        assert_eq!(common::answer(case), expected, "{case}");
        count += 1;
    }
    assert!(count >= 200);
}

#[test]
fn subsequent_anchors_use_the_last_duplicate_on_both_sides_of_the_limit() {
    for n in [3, 16, 17] {
        let mut ids = vec![1; n];
        ids[1] = 2;
        let offsets = (0..n).map(|i| i as f64 * 10.0).collect();
        let rows = Rows::new(ids, vec![10.0; n], offsets).unwrap();
        let place = |id| ModeAnchor::of(&rows, id, 1.0, 0.0, true, 0.0).and_then(|a| a.screen_top);
        assert_eq!(place(2), Some(10.0));
        assert_eq!(place(1), Some((n - 1) as f64 * 10.0));
        assert_eq!(place(3), None);
        assert_eq!(place(2), Some(10.0));
    }
}

#[test]
fn a_mode_change_lands_on_the_anchored_row() {
    let rows = Rows::new(vec![1, 2], vec![10.0, 40.0], vec![0.0, 10.0]).unwrap();
    let anchor = |id, screen_top| Some(ModeAnchor { id, screen_top, line: 30.0, fraction: 0.5 });
    let keys = [Some(7), Some(8)];
    assert_eq!(landing(&rows, &keys, anchor(2, Some(5.0))), Some((8, 5.0)));
    assert_eq!(landing(&rows, &keys, anchor(2, None)), Some((8, 10.0)));
    assert_eq!(landing(&rows, &[Some(7), None], anchor(2, None)), None);
    assert_eq!(landing(&rows, &keys, anchor(3, None)), None);
    assert_eq!(landing(&rows, &keys, None), None);
}

#[test]
fn mode_changes_use_the_last_occurrence_even_when_it_is_not_placed() {
    let rows = Rows::new(vec![7, 3, 7, 3], vec![20.0, 5.0, 40.0, 30.0], vec![0.0, 20.0, 25.0]).unwrap();
    for first in [7, 3, 0] {
        let copy = rows.clone();
        let find = |id| ModeAnchor::of(&copy, id, 40.0, 0.0, true, 5.0);
        let initial = find(first);
        for id in [0, 7, 3, 7] {
            let result = find(id);
            if id == 7 {
                let anchor = result.unwrap();
                assert_eq!(anchor.screen_top, Some(20.0));
                assert_eq!(anchor.fraction, 0.5);
            } else {
                assert!(result.is_none());
            }
        }
        assert_eq!(find(first), initial);
    }
}

#[test]
fn an_explicit_landing_clears_the_parked_anchor() {
    use telegram_news_anchors::{Parked, Scroll};

    let rows = Rows::new(vec![8, 9], vec![50.0; 2], vec![0.0, 50.0]).unwrap();
    let mut parked = Parked::default();
    for scroll in [Scroll::Top, Scroll::Bottom(9)] {
        parked.add(scroll, &rows, 55.0, 0.0);
        parked.add(Scroll::Keep, &rows, 55.0, 0.0);
        assert_eq!(parked.take(), (2, scroll, None));
        parked.add(Scroll::Keep, &rows, 55.0, 0.0);
        parked.add(scroll, &rows, 55.0, 0.0);
        assert_eq!(parked.take(), (2, scroll, None));
    }
    parked.add(Scroll::Keep, &rows, 55.0, 0.0);
    assert_eq!(parked.take(), (1, Scroll::Keep, Some((9, -5.0))));
}
