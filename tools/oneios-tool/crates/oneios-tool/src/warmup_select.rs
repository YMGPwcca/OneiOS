//! Select a bounded, ordered hot list from observed first-use waits in a local trace.

use std::collections::HashMap;
use std::fs::File;
use std::io::{self, BufRead, BufReader, Write};
use std::path::PathBuf;

#[derive(clap::Args, Debug)]
pub(crate) struct Args {
    /// Local xnuhost log containing opt-in pipeline-trace events.
    log: PathBuf,
    /// Maximum number of observed keys to emit.
    #[arg(long, default_value_t = 32, value_parser = clap::value_parser!(u32).range(1..=4096))]
    max_keys: u32,
}

#[derive(Default)]
struct Score {
    wait_ns: u128,
    first: usize,
}

fn trace_wait(line: &str) -> Option<(&str, u64)> {
    let (_, fields) = line.split_once("pipeline-trace ")?;
    let mut key = None;
    let mut context = None;
    let mut cache = None;
    let mut start = None;
    let mut wait = None;
    for field in fields.split_ascii_whitespace() {
        let Some((name, value)) = field.split_once('=') else { continue };
        match name {
            "key" => key = Some(value),
            "context" => context = Some(value),
            "cache" => cache = Some(value),
            "first_use_wait_start_ns" => start = value.parse::<u64>().ok(),
            "first_use_wait_ns" => wait = value.parse::<u64>().ok(),
            _ => {}
        }
    }
    let key = key?;
    if key.len() != 64 || !key.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)) {
        return None;
    }
    if context?.is_empty() || !matches!(cache?, "hit" | "miss" | "unknown") || start? == 0 {
        return None;
    }
    let wait = wait?;
    (wait > 0).then_some((key, wait))
}

fn select(reader: impl BufRead, limit: usize) -> io::Result<Vec<String>> {
    let mut scores: HashMap<String, Score> = HashMap::new();
    for (index, line) in reader.lines().enumerate() {
        let line = line?;
        if let Some((key, wait)) = trace_wait(&line) {
            let score = scores.entry(key.to_owned()).or_insert(Score { wait_ns: 0, first: index });
            score.wait_ns += u128::from(wait);
        }
    }
    let mut ordered: Vec<_> = scores.into_iter().collect();
    ordered.sort_unstable_by(|a, b| b.1.wait_ns.cmp(&a.1.wait_ns).then_with(|| a.1.first.cmp(&b.1.first)));
    Ok(ordered.into_iter().take(limit).map(|(key, _)| key).collect())
}

pub(crate) fn main(args: Args) -> i32 {
    let result =
        File::open(&args.log).and_then(|file| select(BufReader::new(file), args.max_keys as usize)).and_then(|keys| {
            let stdout = io::stdout();
            let mut out = stdout.lock();
            for key in keys {
                writeln!(out, "{key}")?;
            }
            Ok(())
        });
    match result {
        Ok(()) => 0,
        Err(error) => {
            eprintln!("warmup-select: {}: {error}", args.log.display());
            1
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn selects_only_observed_waits_sorted_and_deduplicated() {
        let a = "a".repeat(64);
        let b = "b".repeat(64);
        let c = "c".repeat(64);
        let lines = format!(
            "noise\npipeline-trace key={a} context=1 cache=miss first_use_wait_start_ns=42 first_use_wait_ns=7\n\
             pipeline-trace key={b} context=2 cache=unknown first_use_wait_start_ns=44 first_use_wait_ns=10\n\
             pipeline-trace key={a} context=1 cache=unknown first_use_wait_start_ns=55 first_use_wait_ns=5\n\
             pipeline-trace key={c} context=3 cache=hit first_use_wait_start_ns=0 first_use_wait_ns=0\n\
             pipeline-trace key=bad context=4 cache=miss first_use_wait_start_ns=55 first_use_wait_ns=99\n"
        );
        assert_eq!(select(lines.as_bytes(), 32).unwrap(), vec![a.clone(), b.clone()]);
        assert_eq!(select(lines.as_bytes(), 1).unwrap(), vec![a]);
    }

    #[test]
    fn no_observed_waits_produces_no_fabricated_hot_keys() {
        assert!(select("pipeline-trace key=bogus\n".as_bytes(), 32).unwrap().is_empty());
    }
}
