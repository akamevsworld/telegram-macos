#![forbid(unsafe_code)]

mod list;
mod reading;

pub use list::{Edge, Edges, Pacing, ScrollSpeed};
pub use reading::{ReadingMotion, Step};

fn larger(a: f64, b: f64) -> f64 {
    if b >= a { b } else { a }
}
