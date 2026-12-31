mod common;

use telegram_news_motion::{ReadingMotion, ScrollSpeed, Step};

#[test]
fn recorded_steps_and_orders() {
    for line in include_str!("swift.txt").lines() {
        let (input, expected) = line.split_once(" => ").unwrap();
        assert_eq!(common::answer(input), expected, "{input}");
    }
}

#[test]
fn an_eased_move_skips_follow_and_a_stalled_clock_stops_tracking() {
    let mut m = ReadingMotion::default();
    assert_eq!(m.move_to(50.0, 0.0, 20.0, 1.0, 0.0), Step::Run);
    assert_eq!(m.step(0.5, 0.0, false, true, || unreachable!()), (Some(40.0), true));
    assert_eq!(m.step(1.0, 0.0, false, true, || unreachable!()), (Some(50.0), false));
    assert_eq!(m.track(60.0, 50.0, 20.0, true, 1.0), Step::Run);
    assert_eq!(m.step(1.0, 50.0, false, true, || None), (Some(50.0), false));
}

#[test]
fn shifting_the_list_is_not_a_scroll() {
    let mut speed = ScrollSpeed::default();
    assert_eq!(speed.sampled_at(), None);
    speed.sample(10.0, 0.0);
    speed.shift(80.0);
    speed.sample(90.0, 0.01);
    assert_eq!(speed.sampled_at(), Some(0.01));
    assert_eq!(speed.velocity(0.01), 0.0);
}
