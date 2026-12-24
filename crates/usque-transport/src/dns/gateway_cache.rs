//! Only for internal address lookups on an opted-in L4 Gateway. The resolver
//! owns the cache, so no account, bootstrap or raw DNS relay shares its answers.
use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use bytes::Bytes;
use tokio::sync::OnceCell;
use tokio::time::Instant;

use super::{IpAddr, Resolver, TransportError};
use crate::encrypted_dns::FinalDohResolver;

const CAPACITY: usize = 256;
type Generation = (u64, u64);
type Slot = Arc<OnceCell<Answer>>;

struct Answer {
    query: Vec<u8>,
    response: Bytes,
    expires: Instant,
}

#[derive(Default)]
pub(crate) struct GatewayCache(Mutex<Table>);

#[derive(Default)]
struct Table {
    generation: Option<Generation>,
    slots: HashMap<(String, u16), Slot>,
}

impl GatewayCache {
    // Use the resolver's existing maintenance tick. In-flight callers own their
    // slots independently and cannot repopulate a table cleared on reconnect.
    pub(crate) fn maintain(&self, now: Instant, clear: bool) {
        let mut table = self.0.lock().unwrap_or_else(|e| e.into_inner());
        if clear {
            table.slots.clear();
        } else {
            table.slots.retain(|_, slot| match slot.get() {
                Some(answer) => answer.expires > now,
                None => Arc::strong_count(slot) > 1,
            });
        }
    }

    fn slot(&self, generation: Generation, name: &str, kind: u16) -> Option<Slot> {
        let key = (name.to_ascii_lowercase(), kind);
        let mut table = self.0.lock().unwrap_or_else(|e| e.into_inner());
        if table.generation != Some(generation) {
            table.slots.clear();
            table.generation = Some(generation);
        }
        let slots = &mut table.slots;
        if let Some(slot) = slots.get_mut(&key) {
            if slot
                .get()
                .is_some_and(|answer| Instant::now() >= answer.expires)
            {
                // Existing waiters may still finish the original exchange.
                *slot = Slot::default();
            }
            return Some(slot.clone());
        }
        if slots.len() >= CAPACITY {
            // A live owner/waiter must never lose its place to a new name.
            // When every slot is busy, use the normal bounded DoH path.
            let victim = slots
                .iter()
                .filter(|(_, slot)| Arc::strong_count(slot) == 1)
                .min_by_key(|(_, slot)| slot.get().map(|a| a.expires))
                .map(|(key, _)| key.clone())?;
            slots.remove(&victim);
        }
        Some(slots.entry(key).or_default().clone())
    }
}

impl Resolver {
    pub(super) async fn query_doh(
        &self,
        doh: &FinalDohResolver,
        name: &str,
        query: Vec<u8>,
        kind: u16,
        deadline: Instant,
    ) -> Result<Vec<IpAddr>, TransportError> {
        let exchange = async {
            let response = doh
                .query_answer(&query, deadline)
                .await
                .map_err(|error| TransportError::Dns(error.to_string()))?;
            let values = self.decode_routed(&query, &response.wire, kind)?;
            Ok::<_, TransportError>((query, response, values))
        };
        let Some((generation, slot)) = doh.gateway_cache_generation().and_then(|generation| {
            doh.gateway_cache()
                .slot(generation, name, kind)
                .map(|slot| (generation, slot))
        }) else {
            return exchange.await.map(|(_, _, values)| values);
        };
        let ensure_current = || {
            if doh.gateway_cache_generation() != Some(generation) {
                return Err(TransportError::Dns("network_changed".into()));
            }
            Ok(())
        };
        // Each caller is still bounded by its original deadline. OnceCell lets
        // a waiter take over if the owner is cancelled, without detached I/O.
        let mut fresh = None;
        let answer = slot
            .get_or_try_init(|| async {
                ensure_current()?;
                let (query, response, values) = exchange.await?;
                let expires = response
                    .expires(!values.is_empty())
                    .filter(|_| !values.iter().any(IpAddr::is_unspecified))
                    .unwrap_or_else(Instant::now);
                fresh = Some(values);
                ensure_current()?;
                Ok::<_, TransportError>(Answer {
                    query,
                    response: response.wire,
                    expires,
                })
            })
            .await?;
        // Preserve the verified transaction pair. No cached wire bytes are
        // sent to clients, and CNAME/address policy is checked on every hit.
        let values = match fresh {
            Some(values) => values,
            None => self.decode_routed(&answer.query, &answer.response, kind)?,
        };
        ensure_current()?;
        Ok(values)
    }
}
