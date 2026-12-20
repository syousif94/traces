//! AI Proxy: the paid way to use models without your own key. The user signs in by email in the
//! browser (`ASWebAuthenticationSession`), the proxy hands back a key, and the agent then runs as the
//! OpenRouter provider with base URL `{host}/api/v1` and that key. The contract is in
//! aiproxy/docs/APP_INTEGRATION.md; this is the part that's plain string work (the connect URL and the
//! callback), so it is tested here. Swift does the session, the Keychain and `GET /key`.

use crate::{CoreError, Result};

/// Real money: Stripe live, real OpenRouter models.
pub const LIVE_HOST: &str = "https://aiproxy.sammyy.dev";
/// For development: Stripe test mode, separate accounts; `@example.com` signs in with `000000`.
pub const TEST_HOST: &str = "https://aiproxy-test.sammyy.dev";
const APP: &str = "traces";
/// The callback scheme (ASWebAuthenticationSession catches it; no Info.plist entry needed).
pub const CALLBACK_SCHEME: &str = "traces";

/// What the connect callback carries, stored per server in the Keychain.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct AiProxyAccount {
    pub key: String,
    pub email: String,
    /// `{host}/api/v1`: the agent's OpenRouter base URL.
    pub base_url: String,
}

#[uniffi::export]
pub fn aiproxy_host(test: bool) -> String {
    (if test { TEST_HOST } else { LIVE_HOST }).to_string()
}

/// `{host}/connect?app=traces&redirect_uri=traces://aiproxy&state={state}`
#[uniffi::export]
pub fn aiproxy_connect_url(test: bool, state: String) -> String {
    let mut url = url::Url::parse(&format!("{}/connect", aiproxy_host(test))).expect("valid host");
    url.query_pairs_mut()
        .append_pair("app", APP)
        .append_pair("redirect_uri", &format!("{CALLBACK_SCHEME}://aiproxy"))
        .append_pair("state", &state);
    url.into()
}

/// Reads `traces://aiproxy?key=…&base_url=…&email=…&state=…`. The state must be the one this sign-in
/// sent, and the base URL must be on the server it was sent to (so a key never goes anywhere else).
#[uniffi::export]
pub fn aiproxy_parse_callback(callback: String, test: bool, state: String) -> Result<AiProxyAccount> {
    let bad = |why: &str| CoreError::Invalid(format!("Traces AI sign-in: {why}"));
    let url = url::Url::parse(&callback).map_err(|_| bad("the reply wasn't a URL"))?;
    if url.scheme() != CALLBACK_SCHEME || url.host_str() != Some("aiproxy") {
        return Err(bad("the reply came back to the wrong place"));
    }
    let q: std::collections::HashMap<String, String> = url.query_pairs().into_owned().collect();
    let get = |k: &str| q.get(k).map(|v| v.trim().to_string()).unwrap_or_default();
    if let Some(e) = q.get("error").filter(|e| !e.is_empty()) {
        return Err(bad(e));
    }
    if state.is_empty() || get("state") != state {
        return Err(bad("the reply doesn't match this sign-in; try again"));
    }
    let key = get("key");
    if key.is_empty() {
        return Err(bad("no key came back"));
    }
    let host = aiproxy_host(test);
    let base_url = get("base_url").trim_end_matches('/').to_string();
    if !base_url.starts_with(&format!("{host}/")) {
        return Err(bad("the reply named a different server"));
    }
    Ok(AiProxyAccount { key, email: get("email"), base_url })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn connect_url() {
        assert_eq!(aiproxy_connect_url(false, "abc".into()),
                   "https://aiproxy.sammyy.dev/connect?app=traces&redirect_uri=traces%3A%2F%2Faiproxy&state=abc");
        assert!(aiproxy_connect_url(true, "s".into()).starts_with("https://aiproxy-test.sammyy.dev/connect?app=traces&"));
    }

    #[test]
    fn callback_parses_and_checks_state() {
        let cb = "traces://aiproxy?key=sk-aip-123&base_url=https%3A%2F%2Faiproxy-test.sammyy.dev%2Fapi%2Fv1&email=a%40example.com&state=s1";
        assert_eq!(aiproxy_parse_callback(cb.into(), true, "s1".into()).unwrap(),
                   AiProxyAccount { key: "sk-aip-123".into(), email: "a@example.com".into(), base_url: "https://aiproxy-test.sammyy.dev/api/v1".into() });
        // Unencoded values, as the contract writes them, read the same.
        let raw = "traces://aiproxy?key=sk-aip-1&base_url=https://aiproxy.sammyy.dev/api/v1&email=u@x.com&state=z";
        assert_eq!(aiproxy_parse_callback(raw.into(), false, "z".into()).unwrap().base_url, "https://aiproxy.sammyy.dev/api/v1");
        // Wrong or missing state, another server, a missing key, the wrong scheme: refused.
        assert!(aiproxy_parse_callback(cb.into(), true, "other".into()).is_err());
        assert!(aiproxy_parse_callback(cb.into(), true, "".into()).is_err());
        assert!(aiproxy_parse_callback(cb.into(), false, "s1".into()).is_err());
        assert!(aiproxy_parse_callback(cb.replace("key=sk-aip-123", "key="), true, "s1".into()).is_err());
        assert!(aiproxy_parse_callback(cb.replace("traces://", "inkyai://"), true, "s1".into()).is_err());
        let evil = "traces://aiproxy?key=k&base_url=https://aiproxy-test.sammyy.dev.evil.com/api/v1&state=s";
        assert!(aiproxy_parse_callback(evil.into(), true, "s".into()).is_err());
        assert!(aiproxy_parse_callback("traces://aiproxy?error=cancelled&state=s".into(), true, "s".into()).is_err());
    }
}
