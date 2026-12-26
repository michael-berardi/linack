// Print all timings, including launch and exit. Fail on any failed command or unexpected output.
use std::process::Command;
fn main() {
    let args = std::env::args();
    let runs = args[1].parse::<usize>().unwrap();
    let mut times: Vec<i64> = Vec::new();
    for _ in 0..runs {
        let t = std::time::monotonic_ns();
        let output = Command::new(args[3].as_str()).args(&args[4..]).output().unwrap();
        times.push((std::time::monotonic_ns() - t) / 1000);
        assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
        if args[2] != "-" { assert_eq!(String::from_utf8_lossy(&output.stdout).trim(), args[2].as_str()); }
    }
    println!("microseconds: {:?}", times);
    times.sort();
    println!("median: {} us", times[runs / 2]);
}
