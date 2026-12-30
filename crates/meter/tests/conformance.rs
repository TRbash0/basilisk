//! Replays spec/vectors.json, the same file the Solidity, TypeScript and Go versions use.

use basilisk_meter::{Config, Meter};
use serde::Deserialize;

#[derive(Deserialize)]
struct Vectors {
    cases: Vec<Case>,
}

#[derive(Deserialize)]
struct Case {
    name: String,
    start: u64,
    configs: Vec<[String; 3]>,
    steps: Vec<String>,
}

#[test]
fn vectors() {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/../../spec/vectors.json");
    let vectors: Vectors = serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
    assert!(vectors.cases.len() > 40, "the vector file is missing cases");

    for case in vectors.cases {
        let configs: Vec<Config> = case
            .configs
            .iter()
            .map(|[floor, bps, window]| {
                Config::new(
                    floor.parse().unwrap(),
                    bps.parse().unwrap(),
                    window.parse().unwrap(),
                )
                .unwrap()
            })
            .collect();
        let mut cfg = configs[0];
        let mut meter = Meter::new(&cfg, case.start);
        let numbers: Vec<u128> = case.steps.iter().map(|s| s.parse().unwrap()).collect();

        for (i, row) in numbers.chunks_exact(8).enumerate() {
            let &[op, now, amount, calm, instant, level, anchor, tracked] = row else {
                unreachable!()
            };
            let now = now as u64;
            let mut out = 0;
            match op {
                0 => meter.advance(&cfg, now).unwrap(),
                1 => meter.credit(&cfg, now, amount).unwrap(),
                2 => out = meter.spend(&cfg, now, amount, calm == 1).unwrap(),
                3 => meter.restore(&cfg, now, amount).unwrap(),
                4 => {
                    let next = configs[amount as usize];
                    meter.reconfigure(&cfg, &next, now).unwrap();
                    cfg = next;
                }
                5 => meter.settle(&cfg),
                _ => panic!("unknown operation {op}"),
            }
            assert_eq!(
                (out, meter.level, meter.anchor, meter.tracked),
                (instant, level, anchor, tracked),
                "{} step {i}",
                case.name
            );
        }
    }
}
