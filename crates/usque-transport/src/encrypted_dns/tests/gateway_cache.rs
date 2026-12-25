//! Exercise internal A/AAAA resolution through the in-memory WARP DoH peer.
use super::*;
use crate::dns::Resolver;

fn proxy(harness: &FinalHarness) -> Resolver {
    let streams = Arc::new(crate::dns_stream::StreamDns::new(
        harness.dialer.clone(),
        harness.protector.clone(),
        harness.cancel.clone(),
        Arc::default(),
    ));
    Resolver::for_streams(
        streams,
        vec![],
        usque_core::ProxyDnsMode::Remote,
        harness.protector.clone(),
    )
    .with_warp_dns(Some(harness.resolver.clone()))
}

#[tokio::test]
async fn parallel_and_repeated_lookups_share_one_request_per_family() {
    let harness = FinalHarness::new(Behavior::Echo, Behavior::Echo, true);
    harness.resolver.enable_gateway_reuse();
    let mut pending = JoinSet::new();
    for _ in 0..6 {
        let resolver = proxy(&harness);
        pending.spawn(async move { resolver.resolve("example.test").await.unwrap() });
    }
    let expected: [IpAddr; 2] = [
        "192.0.2.17".parse().unwrap(),
        "2001:db8::17".parse().unwrap(),
    ];
    while let Some(done) = pending.join_next().await {
        assert_eq!(done.unwrap(), expected);
    }
    assert_eq!(
        proxy(&harness).resolve("example.test").await.unwrap(),
        expected
    );
    let requests = harness.dialer.queries.queries.load(Ordering::Acquire);
    harness.stop().await;
    assert_eq!(requests, 2);
}

#[tokio::test(start_paused = true)]
async fn gateway_capacity_evicts_the_earliest_expiring_records_first() {
    let harness = FinalHarness::new(Behavior::Echo, Behavior::Echo, true);
    harness.resolver.enable_gateway_reuse();
    let resolver = proxy(&harness);
    let requests = || harness.dialer.queries.queries.load(Ordering::Acquire);
    resolver.resolve("oldest.test").await.unwrap();
    tokio::time::advance(Duration::from_millis(10)).await;
    // The 128 newer names each contribute one A and one AAAA record.
    for i in 0..128 {
        resolver.resolve(&format!("host-{i}.test")).await.unwrap();
    }
    resolver.resolve("host-0.test").await.unwrap();
    assert_eq!(requests(), 258);
    resolver.resolve("oldest.test").await.unwrap();
    assert_eq!(requests(), 260);
    harness.stop().await;
}

fn ipv4_only(query: &[u8]) -> Vec<u8> {
    if query[query.len() - 3] == 1 {
        return test_response(query, Behavior::Echo);
    }
    let mut response = test_response(query, Behavior::Nodata);
    response[9] = 1;
    // SOA TTL 10, compressed MNAME and RNAME, four timers and MINIMUM 2.
    response.extend_from_slice(&[0xc0, 12, 0, 6, 0, 1, 0, 0, 0, 10, 0, 24]);
    response.extend_from_slice(&[0xc0, 12, 0xc0, 12]);
    response.extend_from_slice(&[0; 16]);
    response.extend_from_slice(&2u32.to_be_bytes());
    response
}

#[tokio::test(start_paused = true)]
async fn ipv4_only_host_rechecks_missing_aaaa_at_soa_minimum_and_a_at_local_cap() {
    let peer = Behavior::Answer(ipv4_only);
    let harness = FinalHarness::new(peer, peer, true);
    harness.resolver.enable_gateway_reuse();
    let resolver = proxy(&harness);
    for (advance, expected) in [(0, 2), (1, 2), (1, 3), (29, 5)] {
        tokio::time::advance(Duration::from_secs(advance)).await;
        let addresses = resolver.resolve("example.test").await.unwrap();
        assert_eq!(addresses, ["192.0.2.17".parse::<IpAddr>().unwrap()]);
        assert_eq!(
            harness.dialer.queries.queries.load(Ordering::Acquire),
            expected
        );
    }
    harness.stop().await;
}

#[tokio::test]
async fn concurrent_uncacheable_empty_answers_share_only_the_in_flight_exchange() {
    let harness = FinalHarness::new(Behavior::Nodata, Behavior::Nodata, true);
    harness.resolver.enable_gateway_reuse();
    let resolver = proxy(&harness);
    let (a, b) = tokio::join!(
        resolver.resolve("example.test"),
        resolver.resolve("example.test")
    );
    assert!(a.is_err() && b.is_err());
    let first = harness.dialer.queries.queries.load(Ordering::Acquire);
    assert!(resolver.resolve("example.test").await.is_err());
    let total = harness.dialer.queries.queries.load(Ordering::Acquire);
    harness.stop().await;
    assert_eq!((first, total), (2, 4));
}

#[tokio::test]
async fn only_opted_in_and_current_resolvers_can_reuse_answers() {
    let harness = FinalHarness::new(Behavior::Echo, Behavior::Echo, true);
    let resolver = proxy(&harness);
    let requests = || harness.dialer.queries.queries.load(Ordering::Acquire);
    for _ in 0..2 {
        resolver.resolve("example.test").await.unwrap();
    }
    assert_eq!(requests(), 4);
    harness.resolver.enable_gateway_reuse();
    for name in ["example.test", "Example.TEST", "other.test"] {
        resolver.resolve(name).await.unwrap();
    }
    assert_eq!(requests(), 8);
    harness.dialer.generation.store(2, Ordering::Release);
    resolver.resolve("example.test").await.unwrap();
    assert_eq!(requests(), 10);
    harness.protector.generation.store(8, Ordering::Release);
    resolver.resolve("example.test").await.unwrap();
    assert_eq!(requests(), 12);

    let other = FinalHarness::new(Behavior::Nxdomain, Behavior::Nxdomain, true);
    other.dialer.generation.store(2, Ordering::Release);
    other.protector.generation.store(8, Ordering::Release);
    other.resolver.enable_gateway_reuse();
    assert!(proxy(&other).resolve("example.test").await.is_err());
    assert_eq!(other.dialer.queries.queries.load(Ordering::Acquire), 2);
    other.stop().await;
    harness.dialer.ready.store(false, Ordering::Release);
    assert!(resolver.resolve("example.test").await.is_err());
    harness.stop().await;
    assert!(resolver.resolve("example.test").await.is_err());
}

fn short_alias(query: &[u8]) -> Vec<u8> {
    if query[query.len() - 3] == 28 {
        return ipv4_only(query);
    }
    let mut response = crate::split_dns::test_cname_response(query, &["alias.test".into()]);
    // First owner is an uncompressed copy of the question name.
    let ttl = query.len() + query.len() - 16 + 4;
    response[ttl..ttl + 4].copy_from_slice(&1u32.to_be_bytes());
    response
}

#[tokio::test(start_paused = true)]
async fn cached_aliases_obey_current_host_and_address_rules_and_shortest_ttl() {
    let peer = Behavior::Answer(short_alias);
    let harness = FinalHarness::new(peer, peer, true);
    harness.resolver.enable_gateway_reuse();
    let resolver = proxy(&harness);
    let ip = "203.0.113.7".parse::<IpAddr>().unwrap();
    assert_eq!(resolver.resolve("example.test").await.unwrap(), [ip]);
    for target in ["alias.test", "203.0.113.7/32"] {
        let policy =
            crate::geo_direct::routing_test_policy(&[(target, usque_core::RoutingAction::Reject)]);
        let blocked = resolver.clone().with_routing(Arc::new(policy));
        assert!(
            blocked
                .resolve("example.test")
                .await
                .unwrap_err()
                .to_string()
                .contains("routing_rejected")
        );
    }
    assert_eq!(harness.dialer.queries.queries.load(Ordering::Acquire), 2);
    tokio::time::advance(Duration::from_secs(1)).await;
    assert_eq!(resolver.resolve("example.test").await.unwrap(), [ip]);
    assert_eq!(harness.dialer.queries.queries.load(Ordering::Acquire), 3);
    harness.stop().await;
}

#[tokio::test]
async fn zero_ttl_and_error_answers_do_not_survive_the_lookup() {
    let zero = Behavior::Answer(|query| {
        let mut reply = test_response(query, Behavior::Echo);
        reply[query.len() + 6..query.len() + 10].fill(0);
        reply
    });
    for peer in [
        zero,
        Behavior::Nxdomain,
        Behavior::BadId,
        Behavior::Servfail,
    ] {
        let harness = FinalHarness::new(peer, peer, true);
        harness.resolver.enable_gateway_reuse();
        let resolver = proxy(&harness);
        for attempt in 1..=2 {
            let result = resolver.resolve("example.test").await;
            assert_eq!(result.is_ok(), matches!(peer, Behavior::Answer(_)));
            assert!(harness.dialer.queries.queries.load(Ordering::Acquire) >= attempt * 2);
        }
        harness.stop().await;
    }
}

#[tokio::test(start_paused = true)]
async fn doh_age_and_cache_directives_limit_reuse_without_modifying_raw_answers() {
    for (age, policy, remaining) in [
        (59, "private, max-age=120", 1),
        (9, "max-age=10", 1),
        (0, "no-store", 0),
    ] {
        let peer = Behavior::CacheHeaders(age, policy);
        let harness = FinalHarness::new(peer, peer, true);
        harness.resolver.enable_gateway_reuse();
        let resolver = proxy(&harness);
        resolver.resolve("example.test").await.unwrap();
        if remaining != 0 {
            resolver.resolve("example.test").await.unwrap();
            assert_eq!(harness.dialer.queries.queries.load(Ordering::Acquire), 2);
            tokio::time::advance(Duration::from_secs(remaining)).await;
        }
        resolver.resolve("example.test").await.unwrap();
        assert_eq!(harness.dialer.queries.queries.load(Ordering::Acquire), 4);
        let query = test_query(42);
        let raw = harness
            .resolver
            .query(&query, Instant::now() + QUERY_TIMEOUT)
            .await
            .unwrap();
        assert_eq!(raw.as_ref(), test_response(&query, Behavior::Echo));
        harness.stop().await;
    }
}

#[tokio::test(start_paused = true)]
async fn readiness_loss_invalidates_answers_even_if_the_dialer_reuses_its_number() {
    let harness = FinalHarness::new(Behavior::Echo, Behavior::Echo, true);
    harness.resolver.enable_gateway_reuse();
    let resolver = proxy(&harness);
    resolver.resolve("example.test").await.unwrap();
    harness.dialer.ready.store(false, Ordering::Release);
    sleep(Duration::from_millis(250)).await;
    harness.dialer.ready.store(true, Ordering::Release);
    sleep(Duration::from_millis(250)).await;
    resolver.resolve("example.test").await.unwrap();
    let requests = harness.dialer.queries.queries.load(Ordering::Acquire);
    harness.stop().await;
    assert_eq!(requests, 4);
}

#[tokio::test(start_paused = true)]
async fn dropping_the_first_lookup_does_not_orphan_a_waiter() {
    let peer = Behavior::Delay(Duration::from_millis(100));
    let harness = FinalHarness::new(peer, peer, true);
    harness.resolver.enable_gateway_reuse();
    let resolver = proxy(&harness);
    let first = resolver.clone();
    let owner = tokio::spawn(async move { first.resolve("example.test").await });
    timeout(Duration::from_secs(1), async {
        while harness.dialer.queries.queries.load(Ordering::Acquire) < 2 {
            sleep(Duration::from_millis(1)).await;
        }
    })
    .await
    .unwrap();
    let second = resolver.clone();
    let waiter = tokio::spawn(async move { second.resolve("example.test").await });
    tokio::task::yield_now().await;
    owner.abort();
    assert!(owner.await.unwrap_err().is_cancelled());
    let expected = timeout(Duration::from_millis(500), waiter)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    assert_eq!(expected.len(), 2);
    assert_eq!(resolver.resolve("example.test").await.unwrap(), expected);
    harness.stop().await;
}

#[cfg(target_os = "macos")]
pub(crate) async fn with_test_gateway(test: impl AsyncFnOnce(Resolver)) {
    let harness = FinalHarness::new(Behavior::Echo, Behavior::Echo, true);
    harness.resolver.enable_gateway_reuse();
    test(proxy(&harness)).await;
    assert_eq!(harness.dialer.queries.queries.load(Ordering::Acquire), 2);
    harness.stop().await;
}
