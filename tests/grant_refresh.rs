use std::cell::Cell;
use tokio::{
    self,
    time::{self, Duration, Instant},
};

#[path = "../native/grant_refresh.rs"]
mod grant_refresh;
use grant_refresh::GrantRefresh;

#[tokio::test]
async fn hit_needs_no_extra_pulse() {
    let refresh = GrantRefresh::new();
    let mut timer = time::interval(Duration::from_secs(5));
    timer.tick().await;
    let mut earliest = Instant::now();
    assert_eq!(refresh.resolve(|| Some(1)).await, Some(1));
    assert!(time::timeout(
        Duration::from_millis(40),
        refresh.next_pulse(&mut timer, &mut earliest)
    )
    .await
    .is_err());
}

#[tokio::test]
async fn missed_publication_and_stale_reply_do_not_lose_wakeups() {
    let refresh = GrantRefresh::new();
    let reads = Cell::new(0);
    let result = time::timeout(
        Duration::from_millis(200),
        refresh.resolve(|| {
            reads.set(reads.get() + 1);
            // A publication races with a lookup still returning the old snapshot.
            refresh.published();
            (reads.get() == 3).then_some(7)
        }),
    )
    .await
    .unwrap();
    assert_eq!(result, Some(7));
}

#[tokio::test]
async fn extra_pulses_are_coalesced_and_rate_limited() {
    let refresh = GrantRefresh::new();
    let mut timer = time::interval(Duration::from_secs(5));
    timer.tick().await;
    let mut earliest = Instant::now();
    let round = Cell::new(0);
    let worker = async {
        refresh.next_pulse(&mut timer, &mut earliest).await;
        let first = Instant::now();
        round.set(1);
        refresh.published();
        refresh.next_pulse(&mut timer, &mut earliest).await;
        assert!(first.elapsed() >= Duration::from_millis(490));
        round.set(2);
        refresh.published();
    };
    let client = async {
        for expected in [1, 2] {
            let check = || (round.get() == expected).then_some(expected);
            let (a, b) = tokio::join!(refresh.resolve(check), refresh.resolve(check));
            assert_eq!((a, b), (Some(expected), Some(expected)));
        }
    };
    time::timeout(Duration::from_secs(2), async {
        tokio::join!(client, worker);
    })
    .await
    .unwrap();
    // No residual request from either pair.
    assert!(time::timeout(
        Duration::from_millis(80),
        refresh.next_pulse(&mut timer, &mut Instant::now())
    )
    .await
    .is_err());
}

#[tokio::test]
async fn unrelated_updates_cannot_authorize_or_extend_the_deadline() {
    let refresh = GrantRefresh::new();
    let started = Instant::now();
    let updates = async {
        loop {
            time::sleep(Duration::from_millis(50)).await;
            refresh.published();
        }
    };
    tokio::select! {
        _ = updates => unreachable!(),
        result = time::timeout(Duration::from_millis(1800), refresh.resolve(|| None::<()>)) => assert_eq!(result.unwrap(), None)
    }
    assert!(started.elapsed() >= Duration::from_millis(1190));
}
