use telegram_news_motion::{Edges, Pacing, ReadingMotion, ScrollSpeed, Step};

fn bits(value: Option<f64>) -> String {
    match value {
        Some(x) if x.is_nan() => "n".into(),
        Some(x) => format!("{:x}", x.to_bits()),
        None => "-".into(),
    }
}

fn action(step: Step) -> String {
    match step {
        Step::Hold => "h".into(),
        Step::Stop => "s".into(),
        Step::Run => "r".into(),
        Step::Place(p) => bits(Some(p)),
    }
}

pub fn answer(line: &str) -> String {
    let mut fields = line.split_ascii_whitespace();
    let kind = fields.next().unwrap();
    let i: usize = fields.next().unwrap().parse().unwrap();
    let [x, y, h, d, t, shift] =
        std::array::from_fn(|_| f64::from_bits(u64::from_str_radix(fields.next().unwrap(), 16).unwrap()));
    let mut out = Vec::new();
    match kind {
        "L" => {
            let mut speed = ScrollSpeed::default();
            speed.sample(x, 0.0);
            speed.shift(shift);
            speed.sample(y, d);
            speed.sample(h, t);
            let mut p = Pacing::default();
            p.settle(d);
            p.republished(d, t);
            out.extend([
                bits(Some(speed.velocity(t))),
                bits(Some(speed.velocity(t + d))),
                speed.has_momentum(t).to_string(),
                bits(Some(p.republish_delay(t))),
            ]);
            let mut edges = Edges::default();
            for now in [d, t, t + 0.05] {
                let shown = (!i.is_multiple_of(7)).then_some(i % 91..i % 91 + 10);
                out.push(
                    edges
                        .reached(x, y, shown, 100, now)
                        .map_or_else(|| "-".into(), |edge| format!("{edge:?}").to_lowercase()),
                );
            }
        }
        "M" => {
            let mut m = ReadingMotion::default();
            m.begin(0.0);
            if i.is_multiple_of(2) {
                out.push(action(m.move_to(y, x, h, d, 0.0)));
            }
            if !i.is_multiple_of(11) {
                out.push(action(m.track(y + shift, x, h, !i.is_multiple_of(5), t)));
            }
            if i % 4 == 1 {
                out.push(action(m.track(y, x, h, true, t)));
            }
            out.extend([bits(Some(m.kept(x + shift))), m.is_moved(x + shift).to_string()]);
            if i % 5 == 1 {
                out.push(bits(m.list_moved(shift, y - x, x)));
            }
            for k in 0..3 {
                let (next, runs) = m.step(
                    t + f64::from(k) / 60.0,
                    x + shift,
                    k == 0 && i.is_multiple_of(4),
                    !i.is_multiple_of(13),
                    || i.is_multiple_of(7).then_some(y),
                );
                out.extend([bits(next), runs.to_string()]);
                if next.is_some() {
                    m.placed = next;
                }
            }
        }
        _ => unreachable!(),
    }
    out.join("|")
}
