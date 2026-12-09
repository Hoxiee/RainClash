use super::hub::{error_response, json_response, log_message};
use super::kill_switch::KillSwitchService;
#[cfg(target_os = "linux")]
use super::site_lock_dns::SystemQueue;
use super::site_lock_dns::{
    validate_names, DnsQueue, GuardedNames, Matcher, Names, NoQueue, LOCKED_MARK, TCP_GATEWAY_MARK,
    TCP_UPSTREAM_MARK, TCP_WORK_MARK, UDP_REPLY_MARK,
};
use super::work_policy::{self, Journal, Phase, Transition, MARKER};
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;
use std::convert::Infallible;
use std::fs::{self, OpenOptions};
use std::io::{ErrorKind, Write};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
#[cfg(unix)]
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
#[cfg(target_os = "linux")]
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
#[cfg(target_os = "linux")]
use std::thread;
use std::time::Duration;
use warp::http::StatusCode;
use warp::{Filter, Rejection};

const STATE_FILE: &str = "site-lock.json";
const MAX_ADDRESSES: usize = 8192;
const MAX_TUN_LENGTH: usize = 15;
const MAX_STDERR_CHARS: usize = 1024;
const MAX_ERROR_ENTRY_CHARS: usize = 64;
// 8192 IPv6 CIDRs plus the largest escaped name list.
const MAX_BODY_BYTES: u64 = 16 * 1024 * 1024;
const HEAL_INTERVAL: Duration = Duration::from_secs(10);
const MAX_LISTED_ELEMENTS: usize = 50;
const MAX_LISTING_BYTES: usize = 64 * 1024;
// ARPHRD_NONE: the device type of TUN devices, RainClash's and any other VPN's.
const TUNNEL_IFTYPE: u16 = 65534;
#[cfg(target_os = "linux")]
const NFT_PATHS: [&str; 3] = ["/usr/sbin/nft", "/usr/bin/nft", "/sbin/nft"];

#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct SiteLockRequest {
    pub(super) tun: String,
    pub(super) addresses: Vec<String>,
    #[serde(default)]
    pub(super) fake: Vec<String>,
    #[serde(default)]
    pub(super) names: Names,
    #[serde(default)]
    pub(super) guarded: Vec<GuardedNames>,
}

impl SiteLockRequest {
    fn name_count(&self) -> usize {
        self.names.count()
            + self
                .guarded
                .iter()
                .map(|lock| lock.names.count())
                .sum::<usize>()
    }

    fn matcher(&self) -> Result<Matcher, String> {
        Matcher::new(&self.names, &self.guarded)
    }
}

#[derive(Debug, PartialEq, Eq)]
pub(super) enum NftError {
    Missing,
    Failed(String),
}

pub(super) trait NftRunner: Send + Sync {
    fn apply(&self, ruleset: &str) -> Result<(), NftError>;
    /// The stored ruleset as nft prints it, or `None` while the table is absent.
    fn stored(&self, table: &str) -> Result<Option<String>, NftError>;
    /// Like `stored`, but a listing failure other than an absent table is an error.
    fn listing(&self, table: &str) -> Result<Option<String>, NftError> {
        self.stored(table)
    }
}

#[derive(Debug, Default, PartialEq, Eq)]
pub(super) struct Addresses {
    pub(super) v4: Vec<(u32, u8)>,
    pub(super) v6: Vec<(u128, u8)>,
}

impl Addresses {
    fn count(&self) -> usize {
        self.v4.len() + self.v6.len()
    }
}

pub(super) fn validate_tun(tun: &str) -> Result<(), String> {
    let valid = tun.len() <= MAX_TUN_LENGTH
        && tun
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'.' | b'-'));
    if valid {
        Ok(())
    } else {
        Err("tun must be at most 15 characters of A-Z, a-z, 0-9, '_', '.' or '-'".to_string())
    }
}

pub(super) fn v4_mask(prefix: u8) -> u32 {
    u32::MAX.checked_shl(32 - u32::from(prefix)).unwrap_or(0)
}

fn v6_mask(prefix: u8) -> u128 {
    u128::MAX.checked_shl(128 - u32::from(prefix)).unwrap_or(0)
}

enum Network {
    V4(u32, u8),
    V6(u128, u8),
}

fn parse_entry(entry: &str) -> Option<Network> {
    let (address, prefix) = match entry.split_once('/') {
        Some((address, prefix)) => {
            if prefix.is_empty() || prefix.len() > 3 || !prefix.bytes().all(|b| b.is_ascii_digit())
            {
                return None;
            }
            (address, Some(prefix.parse::<u8>().ok()?))
        }
        None => (entry, None),
    };
    match address.parse::<IpAddr>().ok()? {
        IpAddr::V4(address) => {
            let prefix = prefix.unwrap_or(32);
            (prefix <= 32).then(|| Network::V4(u32::from(address) & v4_mask(prefix), prefix))
        }
        IpAddr::V6(address) => {
            let prefix = prefix.unwrap_or(128);
            if prefix > 128 {
                return None;
            }
            match address.to_ipv4_mapped() {
                Some(mapped) if prefix >= 96 => {
                    let prefix = prefix - 96;
                    Some(Network::V4(u32::from(mapped) & v4_mask(prefix), prefix))
                }
                _ => Some(Network::V6(u128::from(address) & v6_mask(prefix), prefix)),
            }
        }
    }
}

pub(super) fn normalize(request: &SiteLockRequest) -> Result<Addresses, String> {
    validate_tun(&request.tun)?;
    validate_names(
        std::iter::once(&request.names).chain(
            request
                .guarded
                .iter()
                .flat_map(|lock| [&lock.names, &lock.except]),
        ),
    )?;
    if request.addresses.len() + request.fake.len() > MAX_ADDRESSES {
        return Err(format!("at most {MAX_ADDRESSES} addresses are allowed"));
    }
    prefixes(&request.fake)?;
    prefixes(&request.addresses)
}

/// The fake-ip ranges of a request `normalize` accepted.
pub(super) fn fake_prefixes(request: &SiteLockRequest) -> Addresses {
    prefixes(&request.fake).unwrap_or_default()
}

fn prefixes(entries: &[String]) -> Result<Addresses, String> {
    let mut v4 = BTreeSet::new();
    let mut v6 = BTreeSet::new();
    for entry in entries {
        match parse_entry(entry) {
            Some(Network::V4(address, prefix)) => {
                v4.insert((address, prefix));
            }
            Some(Network::V6(address, prefix)) => {
                v6.insert((address, prefix));
            }
            None => {
                let shown: String = entry.chars().take(MAX_ERROR_ENTRY_CHARS).collect();
                return Err(format!("invalid address or CIDR: {shown:?}"));
            }
        }
    }
    Ok(Addresses {
        v4: v4.into_iter().collect(),
        v6: v6.into_iter().collect(),
    })
}

fn set_block(name: &str, kind: &str, elements: Vec<String>) -> String {
    let mut block = format!("  set {name} {{ type {kind}; flags interval; auto-merge;");
    if !elements.is_empty() {
        block.push_str(&format!(" elements = {{ {} }};", elements.join(", ")));
    }
    block.push_str(" }\n");
    block
}

/// The table and DNS queue of one owner's Helper, so that per-user Helpers
/// never replace each other's rules or compete for one queue.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Scope {
    pub(super) table: String,
    queue: u16,
}

impl Scope {
    pub(super) fn of(uid: u32) -> Self {
        Self {
            table: format!("rainclash_sitelock_{uid}"),
            queue: 0x8000 | (uid & 0x7fff) as u16,
        }
    }
}

/// Off-TUN DNS goes to the helper's queue; `cgroup` is the helper's own, which holds the Core.
struct DnsFilter<'a> {
    cgroup: Option<&'a str>,
    redirect: Option<Ipv4Addr>,
    tcp: Option<(u16, u16)>,
}

// The address an off-TUN query is redirected to. Without the Core's cgroup its own
// upstreams would loop, and without a TUN there is nowhere to redirect.
fn redirect_target(tun: &str, dns: Option<&DnsFilter>) -> Option<Ipv4Addr> {
    let dns = dns?;
    dns.cgroup?;
    if tun.is_empty() {
        return None;
    }
    dns.redirect
}

// One rule per line: nft does not parse a reject statement closed by "}" on its line.
// Without a TUN nothing may reach these addresses but the core's proxied connections.
fn chain_block(name: &str, queue: u16, tun: &str, dns: Option<&DnsFilter>) -> String {
    let output = name == "output";
    let redirect = output && redirect_target(tun, dns).is_some();
    let mut through_tun = String::new();
    if output && dns.is_some() {
        through_tun.push_str("    oifname \"lo\" accept\n");
    }
    if !tun.is_empty() {
        through_tun.push_str(&format!("    oifname \"{tun}\" accept\n"));
    }
    if redirect {
        // The redirected query now targets the TUN's own subnet, which @fake4 holds.
        through_tun.push_str(&format!(
            "    meta mark {LOCKED_MARK:#x} ct status dnat accept\n"
        ));
    } else if !output && dns.is_some() {
        through_tun.push_str(&format!(
            "    meta l4proto {{ tcp, udp }} th dport 53 queue num {queue}\n"
        ));
    }
    format!(
        "  chain {name} {{\n    type filter hook {name} priority filter; policy accept;\n\
         {through_tun}    \
         meta l4proto tcp ip daddr @v4 reject with tcp reset\n    \
         ip daddr @v4 reject with icmpx admin-prohibited\n    \
         meta l4proto tcp ip6 daddr @v6 reject with tcp reset\n    \
         ip6 daddr @v6 reject with icmpx admin-prohibited\n    \
         meta oiftype != {TUNNEL_IFTYPE} meta l4proto tcp ip daddr @fake4 reject with tcp reset\n    \
         meta oiftype != {TUNNEL_IFTYPE} ip daddr @fake4 reject with icmpx admin-prohibited\n    \
         meta oiftype != {TUNNEL_IFTYPE} meta l4proto tcp ip6 daddr @fake6 reject with tcp reset\n    \
         meta oiftype != {TUNNEL_IFTYPE} ip6 daddr @fake6 reject with icmpx admin-prohibited\n  }}\n"
    )
}

// The output queue marks off-TUN DNS for the redirect, and the NAT hooks settle a packet
// at their own priority, before the filter hook. A mark made at the filter priority is
// therefore too late for the redirect, and the guard would drop the query.
fn queue_block(queue: u16, tun: &str, dns: Option<&DnsFilter>) -> String {
    let Some(dns) = dns else {
        return String::new();
    };
    let mut text = String::from("    oifname \"lo\" accept\n");
    if dns.tcp.is_some() {
        text.push_str(&format!(
            "    meta mark {UDP_REPLY_MARK:#x} meta l4proto udp udp sport 53 accept\n    meta mark {UDP_REPLY_MARK:#x} drop\n"
        ));
        text.push_str(&format!(
            "    meta mark {{ {TCP_UPSTREAM_MARK:#x}, {TCP_WORK_MARK:#x} }} meta l4proto tcp th dport 53 accept\n"
        ));
    }
    if !tun.is_empty() {
        text.push_str(&format!("    oifname \"{tun}\" accept\n"));
    }
    // The Core's own upstream DNS must keep working (redir-host mode).
    if let Some(cgroup) = dns.cgroup {
        let level = cgroup.split('/').count();
        text.push_str(&format!(
            "    socket cgroupv2 level {level} \"{cgroup}\" meta l4proto {{ tcp, udp }} th dport 53 accept\n"
        ));
    }
    format!(
        "  chain dns_queue {{\n    type filter hook output priority mangle; policy accept;\n\
         {text}    meta l4proto {{ tcp, udp }} th dport 53 queue num {queue}\n  }}\n"
    )
}

// NAT cannot move an established TCP stream; Helper owns it from SYN instead.
// Postrouting confines each mark to its intended destination after rerouting.
fn redirect_block(tun: &str, dns: Option<&DnsFilter>) -> String {
    let Some(dns) = dns else {
        return String::new();
    };
    let mut text = String::new();
    if let Some((ipv4, ipv6)) = dns.tcp {
        text.push_str(&format!(
            "  chain dns_tcp_redirect {{\n    type nat hook output priority 10; policy accept;\n    \
             meta nfproto ipv4 meta mark {TCP_GATEWAY_MARK:#x} meta l4proto tcp dnat ip to ip saddr : {ipv4}\n    \
             meta nfproto ipv6 meta mark {TCP_GATEWAY_MARK:#x} meta l4proto tcp dnat ip6 to ip6 saddr : {ipv6}\n  }}\n"
        ));
        text.push_str(&format!(
            "  chain dns_tcp_input {{\n    type filter hook input priority -10; policy accept;\n    \
             meta nfproto ipv4 tcp dport {ipv4} iifname \"lo\" ct status dnat accept\n    \
             meta nfproto ipv4 tcp dport {ipv4} reject with tcp reset\n    \
             meta nfproto ipv6 tcp dport {ipv6} iifname \"lo\" ct status dnat accept\n    \
             meta nfproto ipv6 tcp dport {ipv6} reject with tcp reset\n  }}\n"
        ));
    }
    if let (false, Some(_), Some(target)) = (tun.is_empty(), dns.cgroup, dns.redirect) {
        text.push_str(&format!(
            "  chain dns_redirect {{\n    type nat hook output priority 10; policy accept;\n    \
             meta nfproto ipv4 meta mark {LOCKED_MARK:#x} dnat ip to {target}\n  }}\n"
        ));
    }
    let into_tun = if tun.is_empty() {
        String::new()
    } else {
        format!("    meta mark {LOCKED_MARK:#x} ct status dnat oifname \"{tun}\" meta mark set 0 accept\n")
    };
    let work_tcp = if dns.tcp.is_some() {
        match redirect_target(tun, Some(dns)) {
            Some(target) => format!("    meta mark {TCP_WORK_MARK:#x} oifname \"{tun}\" ip daddr {target} tcp dport 53 meta mark set 0 accept\n    meta mark {TCP_WORK_MARK:#x} drop\n"),
            None => format!("    meta mark {TCP_WORK_MARK:#x} drop\n"),
        }
    } else {
        String::new()
    };
    let tcp = dns.tcp.map(|(ipv4, ipv6)| format!(
        "    meta mark {TCP_GATEWAY_MARK:#x} ct status dnat oifname \"lo\" meta nfproto ipv4 tcp dport {ipv4} meta mark set 0 accept\n    \
         meta mark {TCP_GATEWAY_MARK:#x} ct status dnat oifname \"lo\" meta nfproto ipv6 tcp dport {ipv6} meta mark set 0 accept\n    \
         meta mark {TCP_GATEWAY_MARK:#x} drop\n"
    )).unwrap_or_default();
    let udp = if dns.tcp.is_some() {
        format!(
        "    meta mark {UDP_REPLY_MARK:#x} oifname \"lo\" meta l4proto udp udp sport 53 accept\n    meta mark {UDP_REPLY_MARK:#x} drop\n"
    )
    } else {
        String::new()
    };
    text.push_str(&format!(
        "  chain dns_guard {{\n    type filter hook postrouting priority 20; policy accept;\n\
         {udp}{tcp}{work_tcp}{into_tun}    meta mark {LOCKED_MARK:#x} drop\n  }}\n"
    ));
    text
}

// The other end of the TUN's own subnet: routed into the TUN, never local.
#[cfg(target_os = "linux")]
fn tun_peer(tun: &str) -> Option<Ipv4Addr> {
    if tun.is_empty() {
        return None;
    }
    let mut list: *mut libc::ifaddrs = std::ptr::null_mut();
    // SAFETY: getifaddrs fills list, which freeifaddrs releases below.
    if unsafe { libc::getifaddrs(&mut list) } != 0 {
        return None;
    }
    let mut found = None;
    let mut cursor = list;
    while !cursor.is_null() {
        // SAFETY: entries of the getifaddrs list; addresses match their declared family.
        unsafe {
            let entry = &*cursor;
            cursor = entry.ifa_next;
            if entry.ifa_addr.is_null()
                || entry.ifa_netmask.is_null()
                || libc::c_int::from((*entry.ifa_addr).sa_family) != libc::AF_INET
                || std::ffi::CStr::from_ptr(entry.ifa_name).to_bytes() != tun.as_bytes()
            {
                continue;
            }
            let read = |address: *mut libc::sockaddr| {
                u32::from_be((*address.cast::<libc::sockaddr_in>()).sin_addr.s_addr)
            };
            found = subnet_peer(read(entry.ifa_addr), read(entry.ifa_netmask));
        }
        break;
    }
    // SAFETY: list came from a successful getifaddrs.
    unsafe { libc::freeifaddrs(list) };
    found
}

#[cfg(not(target_os = "linux"))]
fn tun_peer(_tun: &str) -> Option<Ipv4Addr> {
    None
}

pub(super) fn subnet_peer(address: u32, mask: u32) -> Option<Ipv4Addr> {
    let network = address & mask;
    let broadcast = network | !mask;
    if broadcast - network < 3 || address == network || address == broadcast {
        return None;
    }
    let peer = if address + 1 < broadcast {
        address + 1
    } else {
        address - 1
    };
    (peer != network).then(|| Ipv4Addr::from(peer))
}

fn elements(addresses: &Addresses) -> (Vec<String>, Vec<String>) {
    let v4 = addresses
        .v4
        .iter()
        .map(|&(address, prefix)| {
            let address = std::net::Ipv4Addr::from(address);
            if prefix == 32 {
                address.to_string()
            } else {
                format!("{address}/{prefix}")
            }
        })
        .collect();
    let v6 = addresses
        .v6
        .iter()
        .map(|&(address, prefix)| {
            let address = Ipv6Addr::from(address);
            if prefix == 128 {
                address.to_string()
            } else {
                format!("{address}/{prefix}")
            }
        })
        .collect();
    (v4, v6)
}

// Locked addresses are rejected on every other interface; the fake-ip range only on
// physical ones, so another VPN handing out the same range keeps working.
fn ruleset(
    scope: &Scope,
    tun: &str,
    addresses: &Addresses,
    fake: &Addresses,
    dns: Option<&DnsFilter>,
) -> String {
    let table = &scope.table;
    let (v4, v6) = elements(addresses);
    let (fake4, fake6) = elements(fake);
    format!(
        "add table inet {table}\ndelete table inet {table}\ntable inet {table} {{\n{}{}{}{}{}{}{}{}}}\n",
        set_block("v4", "ipv4_addr", v4),
        set_block("v6", "ipv6_addr", v6),
        set_block("fake4", "ipv4_addr", fake4),
        set_block("fake6", "ipv6_addr", fake6),
        queue_block(scope.queue, tun, dns),
        chain_block("output", scope.queue, tun, dns),
        chain_block("forward", scope.queue, tun, dns),
        redirect_block(tun, dns),
    )
}

fn delete_ruleset(scope: &Scope) -> String {
    let table = &scope.table;
    format!("add table inet {table}\ndelete table inet {table}\n")
}

// `nft list` prints a different ruleset than the one nft reads, so only what a TUN
// appearing adds is compared: the redirect chain and the address it sends queries to.
fn same_ruleset(stored: &str, wanted: &str) -> bool {
    let target = |text: &str| {
        text.split("dnat ip to ")
            .nth(1)
            .and_then(|rest| rest.split(['\n', ' ', ';']).next())
            .map(str::to_string)
    };
    target(stored) == target(wanted)
}

pub(super) struct SystemNft;

#[cfg(target_os = "linux")]
pub(super) static NFT_COMMAND: Mutex<()> = Mutex::new(());

#[cfg(target_os = "linux")]
impl SystemNft {
    fn run(args: &[&str], input: Option<&str>) -> Result<Vec<u8>, NftError> {
        let _command = NFT_COMMAND.lock().unwrap_or_else(|e| e.into_inner());
        let path = NFT_PATHS
            .iter()
            .map(Path::new)
            .find(|path| path.is_file())
            .ok_or(NftError::Missing)?;
        let failed = |error: std::io::Error| NftError::Failed(error.to_string());
        let mut child = Command::new(path)
            .args(args)
            .env_clear()
            .stdin(if input.is_some() {
                Stdio::piped()
            } else {
                Stdio::null()
            })
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(failed)?;
        // Writing from a thread keeps a large ruleset from deadlocking against nft's output.
        let writer = input.map(|input| {
            let mut stdin = child.stdin.take().expect("piped stdin");
            let input = input.to_owned();
            thread::spawn(move || stdin.write_all(input.as_bytes()))
        });
        let output = child.wait_with_output().map_err(failed)?;
        if let Some(writer) = writer {
            let _ = writer.join();
        }
        if output.status.success() {
            return Ok(output.stdout);
        }
        let stderr = String::from_utf8_lossy(&output.stderr);
        let stderr: String = stderr.trim().chars().take(MAX_STDERR_CHARS).collect();
        Err(NftError::Failed(if stderr.is_empty() {
            format!("nft exited with {}", output.status)
        } else {
            stderr
        }))
    }
}

#[cfg(target_os = "linux")]
impl NftRunner for SystemNft {
    fn apply(&self, ruleset: &str) -> Result<(), NftError> {
        Self::run(&["-f", "-"], Some(ruleset)).map(drop)
    }

    fn stored(&self, table: &str) -> Result<Option<String>, NftError> {
        match Self::run(&["list", "table", "inet", table], None) {
            Ok(listing) => Ok(Some(String::from_utf8_lossy(&listing).into_owned())),
            // nft reports no such table as a failure, which reads as an absent table.
            Err(NftError::Failed(_)) => Ok(None),
            Err(NftError::Missing) => Err(NftError::Missing),
        }
    }

    fn listing(&self, table: &str) -> Result<Option<String>, NftError> {
        match Self::run(&["list", "table", "inet", table], None) {
            Ok(listing) => Ok(Some(String::from_utf8_lossy(&listing).into_owned())),
            Err(NftError::Failed(message)) if message.contains("No such file or directory") => {
                Ok(None)
            }
            Err(error) => Err(error),
        }
    }
}

#[cfg(not(target_os = "linux"))]
impl NftRunner for SystemNft {
    fn apply(&self, _ruleset: &str) -> Result<(), NftError> {
        Err(NftError::Missing)
    }

    fn stored(&self, _table: &str) -> Result<Option<String>, NftError> {
        Err(NftError::Missing)
    }
}

/// An `nft list` text for a reader: long element lists cut short, the whole capped.
pub(super) fn readable_listing(listing: &str) -> String {
    const OPEN: &str = "elements = {";
    let mut text = String::new();
    let mut rest = listing;
    while let Some(start) = rest.find(OPEN) {
        let open = start + OPEN.len();
        let Some(length) = rest[open..].find('}') else {
            break;
        };
        text.push_str(&rest[..open]);
        let elements: Vec<&str> = rest[open..open + length]
            .split(',')
            .map(str::trim)
            .collect();
        if elements.len() > MAX_LISTED_ELEMENTS {
            text.push_str(&format!(
                " {}, … {} more ",
                elements[..MAX_LISTED_ELEMENTS].join(", "),
                elements.len() - MAX_LISTED_ELEMENTS
            ));
        } else {
            text.push_str(&rest[open..open + length]);
        }
        rest = &rest[open + length..];
    }
    text.push_str(rest);
    if text.len() > MAX_LISTING_BYTES {
        let mut end = MAX_LISTING_BYTES;
        while !text.is_char_boundary(end) {
            end -= 1;
        }
        text.truncate(end);
    }
    text
}

/// The Helper's own cgroup, which holds the Core.
#[cfg(target_os = "linux")]
pub(super) fn own_cgroup() -> Option<String> {
    fs::read_to_string("/proc/self/cgroup")
        .ok()
        .and_then(|contents| cgroup_path(&contents))
}

#[cfg(target_os = "linux")]
pub(super) fn system_state_dir(owner: super::linux::Owner) -> PathBuf {
    std::env::var("STATE_DIRECTORY")
        .ok()
        .and_then(|value| value.split(':').next().map(PathBuf::from))
        .filter(|path| path.is_absolute())
        .unwrap_or_else(|| super::linux_install::state_path(owner))
}

/// Replaces `name` in `directory` with `bytes` so a crash leaves the old file or the new one.
pub(super) fn write_atomic(directory: &Path, name: &str, bytes: &[u8]) -> std::io::Result<()> {
    fs::create_dir_all(directory)?;
    let temporary = directory.join(format!("{name}.tmp"));
    let _ = fs::remove_file(&temporary);
    let mut options = OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    options.mode(0o600);
    let mut file = options.open(&temporary)?;
    file.write_all(bytes)?;
    file.sync_all()?;
    drop(file);
    #[cfg(not(windows))]
    fs::rename(&temporary, directory.join(name))?;
    #[cfg(windows)]
    {
        use std::os::windows::ffi::OsStrExt;
        use windows_sys::Win32::Storage::FileSystem::{
            MoveFileExW, MOVEFILE_REPLACE_EXISTING, MOVEFILE_WRITE_THROUGH,
        };
        let wide = |p: &Path| {
            p.as_os_str()
                .encode_wide()
                .chain(Some(0))
                .collect::<Vec<_>>()
        };
        if unsafe {
            MoveFileExW(
                wide(&temporary).as_ptr(),
                wide(&directory.join(name)).as_ptr(),
                MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH,
            )
        } == 0
        {
            return Err(std::io::Error::last_os_error());
        }
    }
    #[cfg(unix)]
    fs::File::open(directory)?.sync_all()?;
    Ok(())
}

pub(super) fn remove_optional(path: &Path) -> std::io::Result<()> {
    match fs::remove_file(path) {
        Err(error) if error.kind() != ErrorKind::NotFound => Err(error),
        _ => Ok(()),
    }
}

fn cgroup_path(proc_cgroup: &str) -> Option<String> {
    let path = proc_cgroup
        .lines()
        .find_map(|line| line.strip_prefix("0::"))?
        .trim_matches('/');
    let valid = !path.is_empty()
        && !path
            .chars()
            .any(|c| c == '"' || c == '\\' || c.is_whitespace() || c.is_control());
    valid.then(|| path.to_string())
}

pub(super) enum HostError {
    Missing,
    Failed(&'static str, String),
}

impl From<NftError> for HostError {
    fn from(error: NftError) -> Self {
        match error {
            NftError::Missing => Self::Missing,
            NftError::Failed(message) => Self::Failed("nftFailed", message),
        }
    }
}

impl std::fmt::Display for HostError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Missing => formatter.write_str("the nft binary was not found"),
            Self::Failed(_, message) => formatter.write_str(message),
        }
    }
}

/// What holds a lock outside the Core: nft on Linux, WFP and NRPT on Windows.
pub(super) trait HostLayer: Send + Sync {
    /// The matcher is the strict one of a request being put; a restore passes none.
    fn apply(
        &self,
        request: &SiteLockRequest,
        addresses: &Addresses,
        matcher: Option<Matcher>,
    ) -> Result<(), HostError>;
    /// Whether the system still holds what applying the request made.
    fn holds(&self, request: &SiteLockRequest, addresses: &Addresses) -> Result<bool, String>;
    fn prepare_work(&self, _transition: &Transition) -> Result<(), String> {
        Err("strict work readback is unavailable on this host".into())
    }
    fn apply_work(
        &self,
        _work: &Journal,
        _request: &SiteLockRequest,
        _addresses: &Addresses,
    ) -> Result<(), String> {
        Err("strict work enforcement unavailable".into())
    }
    fn work_layers(
        &self,
        _work: &Journal,
        _request: &SiteLockRequest,
    ) -> Result<(bool, bool), String> {
        Ok((false, false))
    }
    fn work_absent(&self) -> Result<bool, String> {
        Ok(false)
    }
    fn fence_work_dns(&self) -> Result<(), String> {
        Ok(())
    }
    fn lift(&self) -> Result<(), HostError>;
    /// What GET reports about the layer; `request` is the persisted one.
    fn state(&self, _request: Option<&SiteLockRequest>) -> HostState {
        HostState {
            layer: "wfp",
            problem: None,
            table: None,
            dns_queue: None,
            dns_filter: false,
            ruleset: None,
        }
    }
}

pub(super) struct HostState {
    pub(super) layer: &'static str,
    pub(super) problem: Option<&'static str>,
    pub(super) table: Option<String>,
    pub(super) dns_queue: Option<u16>,
    pub(super) dns_filter: bool,
    pub(super) ruleset: Option<String>,
}

struct NftLayer {
    scope: Scope,
    runner: Box<dyn NftRunner>,
    queue: Arc<dyn DnsQueue>,
    cgroup: Option<String>,
    failed: AtomicBool,
    #[cfg(target_os = "linux")]
    work_table: Mutex<Option<(String, [u8; 32])>>,
}

impl NftLayer {
    /// Starts the queue before a ruleset that sends DNS to it is applied, and
    /// returns the matcher to put back if that ruleset is refused.
    fn prepare_dns(
        &self,
        request: &SiteLockRequest,
        mut matcher: Matcher,
        target: Option<Ipv4Addr>,
    ) -> Result<Option<Arc<Matcher>>, String> {
        if request.name_count() > 0 {
            self.queue.start()?;
        }
        matcher.set_tcp_target(target.map(|ip| std::net::SocketAddr::from((ip, 53))));
        Ok(Some(self.queue.set_matcher(Arc::new(matcher))))
    }

    fn dns_target(&self, request: &SiteLockRequest) -> Option<Ipv4Addr> {
        self.cgroup.as_ref().and_then(|_| tun_peer(&request.tun))
    }

    fn render(&self, request: &SiteLockRequest, addresses: &Addresses) -> String {
        let dns = (request.name_count() > 0).then(|| DnsFilter {
            cgroup: self.cgroup.as_deref(),
            redirect: tun_peer(&request.tun),
            tcp: self.queue.tcp_ports(),
        });
        ruleset(
            &self.scope,
            &request.tun,
            addresses,
            &fake_prefixes(request),
            dns.as_ref(),
        )
    }

    // The queue is started by a policy with names, and a restart rebinds it; a rule
    // sending packets to a queue nobody answers would hold every off-TUN query.
    fn queue_ok(&self, request: &SiteLockRequest) -> bool {
        request.name_count() == 0 || self.queue.running()
    }
}

#[cfg(target_os = "linux")]
fn work_tun_matches(transition: &Transition) -> bool {
    let Ok(name) = std::ffi::CString::new(transition.tun.as_str()) else {
        return false;
    };
    let index = unsafe { libc::if_nametoindex(name.as_ptr()) };
    let flags = fs::read_to_string(
        Path::new("/sys/class/net")
            .join(&transition.tun)
            .join("tun_flags"),
    );
    index != 0
        && u64::from(index) == transition.interface_id
        && flags
            .ok()
            .and_then(|s| u32::from_str_radix(s.trim().trim_start_matches("0x"), 16).ok())
            .is_some_and(|n| n & libc::IFF_TUN as u32 != 0)
        && tun_peer(&transition.tun) == Some(transition.resolver)
}

#[cfg(target_os = "linux")]
impl NftLayer {
    fn work_rules(
        &self,
        work: &Journal,
        request: &SiteLockRequest,
        addresses: &Addresses,
    ) -> String {
        if work.final_off() {
            return self.render(request, addresses);
        }
        let transition = &work.transition;
        let mut request = request.clone();
        if !work_tun_matches(transition) {
            request.tun.clear();
        }
        self.render(&request, addresses).replace(
            &format!("oifname \"{}\"", transition.tun),
            &format!("meta oif {}", transition.interface_id),
        )
    }
}

impl HostLayer for NftLayer {
    fn fence_work_dns(&self) -> Result<(), String> {
        self.queue.fence()
    }
    fn apply(
        &self,
        request: &SiteLockRequest,
        addresses: &Addresses,
        matcher: Option<Matcher>,
    ) -> Result<(), HostError> {
        let strict = matcher.is_some();
        let matcher = matcher.unwrap_or_else(|| Matcher::lenient(&request.names, &request.guarded));
        let previous = self
            .prepare_dns(request, matcher, self.dns_target(request))
            .map_err(|message| HostError::Failed("dnsFilterFailed", message))?;
        let applied = self.runner.apply(&self.render(request, addresses));
        self.failed.store(applied.is_err(), Ordering::SeqCst);
        if applied.is_ok() {
            self.queue.confirm_tcp_rules();
        }
        applied.map_err(|error| {
            if let (true, Some(previous)) = (strict, previous) {
                self.queue.set_matcher(previous);
            }
            error.into()
        })
    }

    fn holds(&self, request: &SiteLockRequest, addresses: &Addresses) -> Result<bool, String> {
        let wanted = self.render(request, addresses);
        let stored = self
            .runner
            .stored(&self.scope.table)
            .map_err(|error| format!("{error:?}"))?
            .is_some_and(|listing| same_ruleset(&listing, &wanted));
        Ok(stored && self.queue_ok(request))
    }

    #[cfg(target_os = "linux")]
    fn prepare_work(&self, transition: &Transition) -> Result<(), String> {
        if (!transition.b.empty() && !work_tun_matches(transition)) || self.cgroup.is_none() {
            return Err("work requires the running managed TUN and its DNS resolver".into());
        }
        SystemNft::run(&["-j", "list", "tables"], None).map_err(|e| format!("{e:?}"))?;
        self.queue.start()
    }

    #[cfg(target_os = "linux")]
    fn apply_work(
        &self,
        work: &Journal,
        request: &SiteLockRequest,
        addresses: &Addresses,
    ) -> Result<(), String> {
        let matcher = request.matcher()?;
        let target = if work.final_off() {
            self.dns_target(request)
        } else if work_tun_matches(&work.transition) {
            Some(work.transition.resolver)
        } else {
            None
        };
        if let Err(error) = self.prepare_dns(request, matcher, target) {
            self.queue.set_matcher(Arc::new(Matcher::unavailable()));
            let rendered = self.work_rules(work, request, addresses);
            let closed = rendered.replace(&format!("queue num {}", self.scope.queue), "drop");
            self.runner.apply(&closed).map_err(|e| format!("{e:?}"))?;
            return Err(error);
        }
        let rendered = self.work_rules(work, request, addresses);
        let bytes = SystemNft::run(&["-j", "-e", "-f", "-"], Some(&rendered))
            .map_err(|e| format!("{e:?}"))?;
        let digest = super::work_nft::fingerprint(&bytes, true, &self.scope.table)?;
        *self.work_table.lock().unwrap_or_else(|e| e.into_inner()) = Some((rendered, digest));
        self.queue.confirm_tcp_rules();
        Ok(())
    }

    #[cfg(target_os = "linux")]
    fn work_layers(
        &self,
        work: &Journal,
        request: &SiteLockRequest,
    ) -> Result<(bool, bool), String> {
        let bytes = SystemNft::run(&["-j", "list", "table", "inet", &self.scope.table], None)
            .map_err(|e| format!("{e:?}"))?;
        let digest = super::work_nft::fingerprint(&bytes, false, &self.scope.table)?;
        let rendered = self.work_rules(work, request, &normalize(request)?);
        let table = (work.transition.b.empty() || work_tun_matches(&work.transition))
            && self
                .work_table
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .as_ref()
                == Some(&(rendered, digest));
        let target = if work.final_off() {
            self.dns_target(request)
        } else if work_tun_matches(&work.transition) {
            Some(work.transition.resolver)
        } else {
            None
        };
        let dns = table
            && (request.name_count() == 0
                || self
                    .queue
                    .holds(&Matcher::digest(&request.names, &request.guarded))
                    && self
                        .queue
                        .holds_tcp_target(target.map(|ip| std::net::SocketAddr::from((ip, 53)))));
        Ok((table, dns))
    }

    fn work_absent(&self) -> Result<bool, String> {
        self.runner
            .listing(&self.scope.table)
            .map(|t| t.is_none())
            .map_err(|e| format!("{e:?}"))
    }

    fn lift(&self) -> Result<(), HostError> {
        self.runner.apply(&delete_ruleset(&self.scope))?;
        self.failed.store(false, Ordering::SeqCst);
        self.queue.set_matcher(Arc::default());
        Ok(())
    }

    fn state(&self, request: Option<&SiteLockRequest>) -> HostState {
        let listing = self.runner.listing(&self.scope.table);
        let running = self.queue.running();
        let problem = match &listing {
            Err(NftError::Missing) => Some("nftMissing"),
            Err(NftError::Failed(_)) => Some("nftFailed"),
            Ok(stored) => request.and_then(|request| {
                if stored.is_none() || self.failed.load(Ordering::SeqCst) {
                    Some("nftFailed")
                } else if request.name_count() > 0 && !running {
                    Some("queueStopped")
                } else {
                    None
                }
            }),
        };
        HostState {
            layer: "nftables",
            problem,
            table: Some(format!("inet {}", self.scope.table)),
            dns_queue: Some(self.scope.queue),
            dns_filter: running,
            ruleset: listing.ok().flatten().map(|text| readable_listing(&text)),
        }
    }
}

pub(super) struct SiteLockService {
    state_dir: PathBuf,
    layer: Box<dyn HostLayer>,
    guard: Mutex<()>,
    #[cfg(target_os = "linux")]
    protected: bool,
}

impl SiteLockService {
    pub(super) fn new(state_dir: PathBuf, scope: Scope, runner: Box<dyn NftRunner>) -> Self {
        Self::with_dns(state_dir, scope, runner, Arc::new(NoQueue), None)
    }

    fn with_dns(
        state_dir: PathBuf,
        scope: Scope,
        runner: Box<dyn NftRunner>,
        queue: Arc<dyn DnsQueue>,
        cgroup: Option<String>,
    ) -> Self {
        let layer = NftLayer {
            scope,
            runner,
            queue,
            cgroup,
            failed: AtomicBool::new(false),
            #[cfg(target_os = "linux")]
            work_table: Mutex::default(),
        };
        Self::with_layer(state_dir, Box::new(layer))
    }

    fn with_layer(state_dir: PathBuf, layer: Box<dyn HostLayer>) -> Self {
        Self {
            state_dir,
            layer,
            guard: Mutex::new(()),
            #[cfg(target_os = "linux")]
            protected: false,
        }
    }

    #[cfg(target_os = "linux")]
    pub(super) fn system() -> Self {
        // SAFETY: getuid and getgid have no preconditions.
        let owner = super::linux::Owner {
            uid: unsafe { libc::getuid() },
            gid: unsafe { libc::getgid() },
        };
        let state_dir = system_state_dir(owner);
        let cgroup = own_cgroup();
        let scope = Scope::of(owner.uid);
        let queue = SystemQueue::shared(scope.queue);
        let mut service = Self::with_dns(state_dir, scope, Box::new(SystemNft), queue, cgroup);
        service.protected = true;
        service
    }

    // The install root only administrators and the service can write.
    #[cfg(all(windows, feature = "windows-service"))]
    pub(super) fn system() -> Self {
        let state_dir = super::windows_install::install_root_path().unwrap_or_default();
        Self::with_layer(
            state_dir,
            Box::new(super::site_lock_windows::WindowsLayer::default()),
        )
    }

    #[cfg(not(any(target_os = "linux", all(windows, feature = "windows-service"))))]
    pub(super) fn system() -> Self {
        Self::new(PathBuf::new(), Scope::of(0), Box::new(SystemNft))
    }

    fn state_file(&self) -> PathBuf {
        self.state_dir.join(STATE_FILE)
    }

    fn load(&self) -> Result<Option<SiteLockRequest>, String> {
        match fs::read(self.state_file()) {
            Ok(bytes) => serde_json::from_slice(&bytes)
                .map(Some)
                .map_err(|error| format!("site lock state is unreadable: {error}")),
            Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
            Err(error) => Err(format!("site lock state cannot be read: {error}")),
        }
    }

    fn persist(&self, request: &SiteLockRequest) -> std::io::Result<()> {
        write_atomic(&self.state_dir, STATE_FILE, &serde_json::to_vec(request)?)
    }

    fn remove_state(&self) -> std::io::Result<()> {
        remove_optional(&self.state_file())
    }

    fn work_state(&self) -> Result<Option<Journal>, String> {
        #[cfg(target_os = "linux")]
        if self.protected {
            return super::work_store::load(unsafe { libc::getuid() });
        }
        Journal::load(&self.state_dir)
    }

    fn persist_work(&self, journal: &Journal) -> Result<(), String> {
        #[cfg(target_os = "linux")]
        if self.protected {
            return super::work_store::persist(journal);
        }
        journal.persist(&self.state_dir)
    }

    fn mark_work(&self) -> Result<(), String> {
        #[cfg(target_os = "linux")]
        if self.protected {
            return Ok(());
        }
        write_atomic(&self.state_dir, MARKER, b"1\n").map_err(|e| e.to_string())
    }

    fn unmark_work(&self) -> Result<(), String> {
        #[cfg(target_os = "linux")]
        if self.protected {
            return Ok(());
        }
        remove_optional(&self.state_dir.join(MARKER)).map_err(|e| e.to_string())?;
        #[cfg(unix)]
        fs::File::open(&self.state_dir)
            .and_then(|f| f.sync_all())
            .map_err(|e| e.to_string())?;
        Ok(())
    }

    fn validate_work_edit(&self, work: &Journal, personal: &SiteLockRequest) -> Result<(), String> {
        for phase in [Phase::Covering, Phase::Final] {
            let mut policy = work.clone();
            policy.phase = phase;
            if let Some(effective) = policy.compose(Some(personal.clone()))? {
                normalize(&effective)?;
                effective.matcher()?;
            }
        }
        Ok(())
    }

    fn apply_guard(&self, work: &Journal, personal: Option<SiteLockRequest>) -> Result<(), String> {
        if !work.off() {
            self.mark_work()?;
        }
        match work.compose(personal)? {
            Some(request) => self.layer.apply_work(work, &request, &normalize(&request)?),
            None => self.layer.lift().map_err(|e| e.to_string()),
        }
    }

    fn observed(
        &self,
        work: &Journal,
        personal: Option<SiteLockRequest>,
    ) -> Result<(bool, bool), String> {
        match work.compose(personal)? {
            Some(request) => self.layer.work_layers(work, &request),
            None => self.layer.work_absent().map(|absent| (absent, absent)),
        }
    }

    fn work_status(&self, work: Option<&Journal>) -> Result<serde_json::Value, String> {
        let Some(work) = work else {
            return Ok(
                serde_json::json!({"journal": null, "address": false, "dns": false, "persisted": false}),
            );
        };
        let (address, dns) = if work.phase == Phase::Prepared {
            (false, false)
        } else {
            self.observed(work, self.load()?).unwrap_or((false, false))
        };
        Ok(serde_json::json!({"journal":work, "address":address, "dns":dns, "persisted":true}))
    }

    fn check_work(&self, transition: Transition) -> Result<serde_json::Value, String> {
        #[cfg(target_os = "linux")]
        if self.protected && !super::work_store::writable() {
            return Err("protected work writer is unavailable".into());
        }
        let _guard = self.guard.lock().unwrap_or_else(|e| e.into_inner());
        let current = self.work_state()?;
        let candidate = Journal::new(transition)?;
        if let Some(previous) = &current {
            let expected = if previous.phase == Phase::Open {
                previous.transition.b.clone()
            } else {
                previous.transition.a.union(&previous.transition.b)
            };
            if candidate.digest != previous.digest
                && (candidate.transition.generation <= previous.transition.generation
                    || candidate.transition.a != expected)
            {
                return Err("stale or unfinished work transition".into());
            }
        } else if !candidate.transition.a.empty() {
            return Err("first work activation requires empty A".into());
        }
        let personal = self.load()?;
        for phase in [Phase::Covering, Phase::Final] {
            let mut state = candidate.clone();
            state.phase = phase;
            if let Some(request) = state.compose(personal.clone())? {
                normalize(&request)?;
                request.matcher()?;
            }
        }
        self.layer.prepare_work(&candidate.transition)?;
        self.work_status(current.as_ref())
    }

    fn put_work(&self, command: work_policy::Command) -> Result<serde_json::Value, String> {
        use work_policy::Command::*;
        let _guard = self.guard.lock().unwrap_or_else(|e| e.into_inner());
        let current = self.work_state()?;
        let personal = self.load()?;
        let (phase, generation, digest) = match command {
            Prepared { transition } => {
                let candidate = Journal::new(transition)?;
                if let Some(previous) = &current {
                    if candidate.digest == previous.digest && previous.phase == Phase::Prepared {
                        self.mark_work()?;
                        return self.work_status(Some(previous));
                    }
                    let expected = if previous.phase == Phase::Open {
                        previous.transition.b.clone()
                    } else {
                        previous.transition.a.union(&previous.transition.b)
                    };
                    if candidate.transition.generation <= previous.transition.generation
                        || candidate.transition.a != expected
                    {
                        return Err("stale or unfinished work transition".into());
                    }
                } else if !candidate.transition.a.empty() {
                    return Err("first work activation requires empty A".into());
                }
                let mut target = candidate.clone();
                target.phase = Phase::Covering;
                let union = target
                    .compose(personal.clone())?
                    .ok_or("missing work coverage")?;
                normalize(&union)?;
                union.matcher()?;
                let mut final_state = candidate.clone();
                final_state.phase = Phase::Final;
                if let Some(request) = final_state.compose(personal)? {
                    normalize(&request)?;
                    request.matcher()?;
                }
                self.layer.prepare_work(&candidate.transition)?;
                self.mark_work()?;
                self.persist_work(&candidate)?;
                return self.work_status(Some(&candidate));
            }
            Covered { generation, digest } => (Phase::Covered, generation, digest),
            Armed { generation, digest } => (Phase::Armed, generation, digest),
            Final { generation, digest } => (Phase::Final, generation, digest),
            Open { generation, digest } => (Phase::Open, generation, digest),
        };
        let mut work = current.ok_or("no prepared work transition")?;
        if work.transition.generation != generation || work.digest != digest {
            return Err("stale work generation or digest".into());
        }
        if work.phase != phase {
            let valid = matches!(
                (work.phase, phase),
                (Phase::Prepared | Phase::Covering, Phase::Covered)
                    | (Phase::Covered, Phase::Armed)
                    | (Phase::Armed | Phase::Committing, Phase::Final)
                    | (Phase::Final, Phase::Open)
            );
            if !valid {
                return Err("invalid work phase transition".into());
            }
            if matches!(phase, Phase::Covered | Phase::Final) {
                work.phase = if phase == Phase::Final {
                    Phase::Committing
                } else {
                    Phase::Covering
                };
                self.persist_work(&work)?;
            }
            if matches!(phase, Phase::Covered | Phase::Final) {
                self.apply_guard(&work, personal.clone())?;
            }
            if self.observed(&work, personal)? != (true, true) {
                return Err("work address and DNS readback required".into());
            }
            if phase == Phase::Armed {
                self.layer.fence_work_dns()?;
            }
            work.phase = phase;
            self.persist_work(&work)?;
        }
        if work.off() {
            self.unmark_work()?;
        }
        self.work_status(Some(&work))
    }

    /// Re-applies the persisted lock; a missing file is not an error.
    pub(super) fn restore(&self) -> Result<(), String> {
        let _guard = self.guard.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(work) = self.work_state()? {
            return self.apply_guard(&work, self.load()?);
        }
        match self.load()? {
            Some(request) => self.enforce(&request),
            None => Ok(()),
        }
    }

    /// Re-applies the persisted lock when the system no longer holds what the current
    /// TUN produces, as after a firewall reset or a policy applied while the TUN was
    /// still coming up; true when it did.
    pub(super) fn heal(&self) -> Result<bool, String> {
        let _guard = self.guard.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(work) = self.work_state()? {
            let personal = self.load()?;
            if self.observed(&work, personal.clone()).ok() == Some((true, true)) {
                return Ok(false);
            }
            return self.apply_guard(&work, personal).map(|()| true);
        }
        let Some(request) = self.load()? else {
            return Ok(false);
        };
        let addresses = normalize(&request)?;
        if self.layer.holds(&request, &addresses)? {
            return Ok(false);
        }
        self.enforce(&request).map(|()| true)
    }

    fn enforce(&self, request: &SiteLockRequest) -> Result<(), String> {
        let addresses = normalize(request)?;
        self.layer
            .apply(request, &addresses, None)
            .map_err(|error| error.to_string())
    }

    /// Lifts the lock and drops the persisted state; used by uninstall.
    pub(super) fn clear(&self) -> Result<(), String> {
        let _guard = self.guard.lock().unwrap_or_else(|e| e.into_inner());
        if self.work_state()?.is_some_and(|journal| !journal.off()) {
            return Err("disable strict work protection before cleanup".into());
        }
        match self.layer.lift() {
            Ok(()) | Err(HostError::Missing) => {}
            Err(HostError::Failed(_, message)) => return Err(message),
        }
        self.remove_state().map_err(|error| error.to_string())
    }

    fn put(&self, request: SiteLockRequest) -> warp::reply::Response {
        if !SUPPORTED {
            return unsupported();
        }
        let addresses = match normalize(&request) {
            Ok(addresses) => addresses,
            Err(message) => {
                return error_response("invalidRequest", message, StatusCode::BAD_REQUEST)
            }
        };
        let matcher = match request.matcher() {
            Ok(matcher) => matcher,
            Err(message) => {
                return error_response("invalidRequest", message, StatusCode::BAD_REQUEST)
            }
        };
        let _guard = self.guard.lock().unwrap_or_else(|e| e.into_inner());
        match self.work_state() {
            Err(e) => return work_failure(e),
            Ok(Some(work)) if !work.off() => {
                if let Err(e) = self
                    .validate_work_edit(&work, &request)
                    .and_then(|()| self.apply_guard(&work, Some(request.clone())))
                {
                    return work_failure(e);
                }
            }
            _ => {
                if let Err(error) = self.layer.apply(&request, &addresses, Some(matcher)) {
                    return host_response(error);
                }
            }
        }
        if let Err(error) = self.persist(&request) {
            return error_response(
                "internalError",
                format!("site lock is active but its state could not be saved: {error}"),
                StatusCode::INTERNAL_SERVER_ERROR,
            );
        }
        json_response(
            &serde_json::json!({
                "active": true,
                "addresses": addresses.count(),
                "names": request.name_count(),
            }),
            StatusCode::OK,
        )
    }

    fn delete(&self) -> warp::reply::Response {
        if !SUPPORTED {
            return unsupported();
        }
        let _guard = self.guard.lock().unwrap_or_else(|e| e.into_inner());
        match self.work_state() {
            Err(e) => return work_failure(e),
            Ok(Some(work)) if !work.off() => {
                if let Err(e) = self.apply_guard(&work, None) {
                    return work_failure(e);
                }
            }
            _ => match self.layer.lift() {
                Ok(()) => {}
                // Without nft there is no table to delete unless a lock was persisted.
                Err(error) if self.state_file().exists() => return host_response(error),
                Err(_) => {}
            },
        }
        if let Err(error) = self.remove_state() {
            return error_response(
                "internalError",
                format!("site lock state could not be removed: {error}"),
                StatusCode::INTERNAL_SERVER_ERROR,
            );
        }
        json_response(&serde_json::json!({"active": false}), StatusCode::OK)
    }

    fn get(&self) -> warp::reply::Response {
        if !SUPPORTED {
            return unsupported();
        }
        let _guard = self.guard.lock().unwrap_or_else(|e| e.into_inner());
        let state = self.load().and_then(|request| {
            request
                .map(|request| normalize(&request).map(|addresses| (request, addresses)))
                .transpose()
        });
        let state = match state {
            Ok(state) => state,
            Err(message) => {
                return error_response("internalError", message, StatusCode::INTERNAL_SERVER_ERROR)
            }
        };
        let host = self.layer.state(state.as_ref().map(|(request, _)| request));
        let mut body = match &state {
            Some((request, addresses)) => serde_json::json!({
                "active": true,
                "tun": request.tun,
                "addresses": addresses.count(),
                "names": request.name_count(),
                "fake": fake_prefixes(request).count(),
            }),
            None => serde_json::json!({
                "active": false, "tun": null, "addresses": 0, "names": 0, "fake": 0,
            }),
        };
        let fields = body.as_object_mut().expect("an object literal");
        fields.insert("layer".into(), host.layer.into());
        fields.insert("problem".into(), host.problem.into());
        fields.insert("table".into(), host.table.into());
        fields.insert("dnsQueue".into(), host.dns_queue.into());
        fields.insert("dnsFilter".into(), host.dns_filter.into());
        fields.insert("ruleset".into(), host.ruleset.into());
        json_response(&body, StatusCode::OK)
    }
}

const SUPPORTED: bool = cfg!(any(
    target_os = "linux",
    all(windows, feature = "windows-service")
));

pub(super) fn host_response(error: HostError) -> warp::reply::Response {
    match error {
        HostError::Missing => error_response(
            "nftMissing",
            "the nft binary was not found",
            StatusCode::INTERNAL_SERVER_ERROR,
        ),
        HostError::Failed(code, message) => {
            error_response(code, message, StatusCode::INTERNAL_SERVER_ERROR)
        }
    }
}

fn unsupported() -> warp::reply::Response {
    error_response(
        "unsupported",
        "site lock is not available on this system",
        StatusCode::NOT_IMPLEMENTED,
    )
}

/// Re-applies a lock or kill switch block the system lost and retries a restore that
/// failed at boot. A repeated error is logged once.
pub(super) async fn keep_healed_with(
    site_lock: Arc<SiteLockService>,
    kill_switch: Option<Arc<KillSwitchService>>,
) {
    let mut interval = tokio::time::interval(HEAL_INTERVAL);
    interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    interval.tick().await;
    let mut reported: Option<String> = None;
    let mut kill_switch_reported: Option<String> = None;
    loop {
        interval.tick().await;
        if let Some(kill_switch) = kill_switch.clone() {
            if let Ok(outcome) = tokio::task::spawn_blocking(move || kill_switch.heal()).await {
                match outcome {
                    Ok(healed) => {
                        if healed {
                            log_message("Helper re-synced the kill switch block".to_string());
                        }
                        kill_switch_reported = None;
                    }
                    Err(error) if kill_switch_reported.as_ref() != Some(&error) => {
                        log_message(format!("Helper could not re-sync the kill switch: {error}"));
                        kill_switch_reported = Some(error);
                    }
                    Err(_) => {}
                }
            }
        }
        let service = site_lock.clone();
        let Ok(outcome) = tokio::task::spawn_blocking(move || service.heal()).await else {
            continue;
        };
        match outcome {
            Ok(healed) => {
                if healed {
                    log_message("Helper re-applied the site lock the system lost".to_string());
                }
                reported = None;
            }
            Err(error) if reported.as_ref() != Some(&error) => {
                log_message(format!("Helper could not re-apply the site lock: {error}"));
                reported = Some(error);
            }
            Err(_) => {}
        }
    }
}

async fn blocking(
    service: Arc<SiteLockService>,
    work: impl FnOnce(&SiteLockService) -> warp::reply::Response + Send + 'static,
) -> Result<warp::reply::Response, Infallible> {
    Ok(tokio::task::spawn_blocking(move || work(&service))
        .await
        .unwrap_or_else(|error| {
            error_response(
                "internalError",
                format!("site lock task failed: {error}"),
                StatusCode::INTERNAL_SERVER_ERROR,
            )
        }))
}

fn work_failure(message: String) -> warp::reply::Response {
    error_response("workPolicyUnavailable", message, StatusCode::CONFLICT)
}

pub(super) fn routes(
    service: Arc<SiteLockService>,
) -> impl Filter<Extract = (warp::reply::Response,), Error = Rejection> + Clone {
    let with_service = warp::any().map(move || service.clone());
    let base = warp::path("site-lock").and(warp::path::end());
    let put = base
        .and(warp::put())
        .and(with_service.clone())
        .and(warp::body::content_length_limit(MAX_BODY_BYTES))
        .and(warp::body::json())
        .and_then(|service, request: SiteLockRequest| {
            blocking(service, move |service| service.put(request))
        });
    let delete = base
        .and(warp::delete())
        .and(with_service.clone())
        .and_then(|service| blocking(service, SiteLockService::delete));
    let get = base
        .and(warp::get())
        .and(with_service.clone())
        .and_then(|service| blocking(service, SiteLockService::get));
    put.or(delete).unify().or(get).unify()
}

pub(super) fn work_routes(
    service: Arc<SiteLockService>,
    pid: Option<u32>,
) -> impl Filter<Extract = (warp::reply::Response,), Error = Rejection> + Clone {
    let with_service = warp::any().map(move || service.clone());
    let work = warp::path("work-policy").and(warp::path::end());
    let get_work = work
        .and(warp::get())
        .and(with_service.clone())
        .and_then(|service| {
            blocking(service, |s| {
                let _guard = s.guard.lock().unwrap_or_else(|e| e.into_inner());
                match s.work_state().and_then(|w| s.work_status(w.as_ref())) {
                    Ok(status) => json_response(&status, StatusCode::OK),
                    Err(e) => work_failure(e),
                }
            })
        });
    let put_work = work
        .and(warp::put())
        .and(with_service.clone())
        .and(warp::body::content_length_limit(work_policy::MAX_BODY))
        .and(warp::body::json())
        .and_then(move |service, command| {
            blocking(service, move |s| {
                super::hub::managed_work_request(pid, || match s.put_work(command) {
                    Ok(status) => json_response(&status, StatusCode::OK),
                    Err(e) => work_failure(e),
                })
            })
        });
    let check_work = warp::path("work-policy")
        .and(warp::path("check"))
        .and(warp::path::end())
        .and(warp::post())
        .and(with_service)
        .and(warp::body::content_length_limit(work_policy::MAX_BODY))
        .and(warp::body::json())
        .and_then(move |service, transition| {
            blocking(service, move |s| {
                super::hub::managed_work_request(pid, || match s.check_work(transition) {
                    Ok(status) => json_response(&status, StatusCode::OK),
                    Err(e) => work_failure(e),
                })
            })
        });
    get_work.or(put_work).unify().or(check_work).unify()
}

#[cfg(all(test, target_os = "linux"))]
mod tests {
    use super::*;
    use crate::service::hub::{caller_routes_with, Caller};
    use crate::service::site_lock_dns::{MAX_NAMES, MAX_NAME_BYTES_TOTAL};
    use serde_json::{json, Value};
    use std::sync::atomic::{AtomicBool, Ordering};

    const CGROUP: &str = "system.slice/rainclash-helper-1000.service";
    const UID: u32 = 1000;

    #[derive(Default)]
    struct FakeQueue {
        nft: Mutex<Option<Arc<FakeNft>>>,
        starts: Mutex<Vec<usize>>,
        matchers: Mutex<Vec<Arc<Matcher>>>,
        fail: AtomicBool,
    }

    impl DnsQueue for FakeQueue {
        fn start(&self) -> Result<(), String> {
            if self.fail.load(Ordering::SeqCst) {
                return Err("bind refused".to_string());
            }
            let applied = self
                .nft
                .lock()
                .unwrap()
                .as_ref()
                .map_or(0, |nft| nft.calls().len());
            self.starts.lock().unwrap().push(applied);
            Ok(())
        }

        fn running(&self) -> bool {
            !self.starts.lock().unwrap().is_empty() && !self.fail.load(Ordering::SeqCst)
        }

        fn set_matcher(&self, matcher: Arc<Matcher>) -> Arc<Matcher> {
            let mut matchers = self.matchers.lock().unwrap();
            let previous = matchers.last().cloned().unwrap_or_default();
            matchers.push(matcher);
            previous
        }
    }

    struct SharedQueue(Arc<FakeQueue>);

    impl DnsQueue for SharedQueue {
        fn start(&self) -> Result<(), String> {
            self.0.start()
        }

        fn running(&self) -> bool {
            self.0.running()
        }

        fn set_matcher(&self, matcher: Arc<Matcher>) -> Arc<Matcher> {
            self.0.set_matcher(matcher)
        }
    }

    #[derive(Default)]
    struct FakeNft {
        calls: Mutex<Vec<String>>,
        outcome: Mutex<Option<NftError>>,
        stored: Mutex<Option<String>>,
        stored_failure: Mutex<Option<NftError>>,
    }

    impl FakeNft {
        fn failing(error: NftError) -> Arc<Self> {
            let fake = Arc::new(Self::default());
            *fake.outcome.lock().unwrap() = Some(error);
            fake
        }

        fn calls(&self) -> Vec<String> {
            self.calls.lock().unwrap().clone()
        }
    }

    struct SharedNft(Arc<FakeNft>);

    impl NftRunner for SharedNft {
        fn apply(&self, ruleset: &str) -> Result<(), NftError> {
            self.0.calls.lock().unwrap().push(ruleset.to_string());
            match &*self.0.outcome.lock().unwrap() {
                Some(NftError::Missing) => Err(NftError::Missing),
                Some(NftError::Failed(message)) => Err(NftError::Failed(message.clone())),
                None => Ok(()),
            }
        }

        fn stored(&self, _table: &str) -> Result<Option<String>, NftError> {
            match &*self.0.stored_failure.lock().unwrap() {
                Some(NftError::Missing) => Err(NftError::Missing),
                Some(NftError::Failed(message)) => Err(NftError::Failed(message.clone())),
                None => Ok(self.0.stored.lock().unwrap().clone()),
            }
        }
    }

    struct Fixture {
        directory: PathBuf,
        fake: Arc<FakeNft>,
        queue: Arc<FakeQueue>,
        service: Arc<SiteLockService>,
    }

    impl Fixture {
        fn new(name: &str) -> Self {
            Self::with(name, Arc::new(FakeNft::default()))
        }

        fn with(name: &str, fake: Arc<FakeNft>) -> Self {
            Self::build(name, fake, Some(CGROUP))
        }

        fn build(name: &str, fake: Arc<FakeNft>, cgroup: Option<&str>) -> Self {
            let queue = Arc::new(FakeQueue::default());
            *queue.nft.lock().unwrap() = Some(fake.clone());
            let directory = std::env::temp_dir()
                .join(format!("rainclash-sitelock-{name}-{}", std::process::id()));
            let _ = fs::remove_dir_all(&directory);
            fs::create_dir_all(&directory).unwrap();
            let service = Arc::new(SiteLockService::with_dns(
                directory.clone(),
                Scope::of(UID),
                Box::new(SharedNft(fake.clone())),
                Arc::new(SharedQueue(queue.clone())),
                cgroup.map(str::to_string),
            ));
            Self {
                directory,
                fake,
                queue,
                service,
            }
        }

        async fn send(&self, method: &str, body: Option<Value>) -> (StatusCode, Value) {
            let mut request = warp::test::request().method(method).path("/site-lock");
            if let Some(body) = body {
                request = request.json(&body);
            }
            let response = request.reply(&routes(self.service.clone())).await;
            (
                response.status(),
                serde_json::from_slice(response.body()).unwrap(),
            )
        }
    }

    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.directory);
        }
    }

    fn request(tun: &str, addresses: &[&str]) -> SiteLockRequest {
        SiteLockRequest {
            tun: tun.to_string(),
            addresses: addresses.iter().map(|value| value.to_string()).collect(),
            fake: Vec::new(),
            names: Names::default(),
            guarded: Vec::new(),
        }
    }

    fn named(tun: &str, suffix: &[&str]) -> SiteLockRequest {
        let mut request = request(tun, &["203.0.113.0/24"]);
        request.names.suffix = suffix.iter().map(|value| value.to_string()).collect();
        request
    }

    fn rules(tun: &str, addresses: &[&str]) -> String {
        let request = request(tun, addresses);
        ruleset(
            &Scope::of(UID),
            tun,
            &normalize(&request).unwrap(),
            &fake_prefixes(&request),
            None,
        )
    }

    fn dns_rules(tun: &str, cgroup: Option<&str>) -> String {
        let request = named(tun, &["chatgpt.com"]);
        let filter = DnsFilter {
            cgroup,
            redirect: Some(Ipv4Addr::new(198, 18, 0, 2)),
            tcp: None,
        };
        ruleset(
            &Scope::of(UID),
            tun,
            &normalize(&request).unwrap(),
            &fake_prefixes(&request),
            Some(&filter),
        )
    }

    #[test]
    fn ruleset_holds_both_families_to_the_tun_in_output_and_forward() {
        let text = rules("tun0", &["203.0.113.0/24", "2001:db8::/32", "198.51.100.7"]);
        assert!(text.starts_with(
            "add table inet rainclash_sitelock_1000\ndelete table inet rainclash_sitelock_1000\ntable inet rainclash_sitelock_1000 {\n"
        ));
        assert!(text.contains(
            "set v4 { type ipv4_addr; flags interval; auto-merge; elements = { 198.51.100.7, 203.0.113.0/24 }; }"
        ));
        assert!(text.contains(
            "set v6 { type ipv6_addr; flags interval; auto-merge; elements = { 2001:db8::/32 }; }"
        ));
        for hook in ["output", "forward"] {
            assert!(text.contains(&format!(
                "  chain {hook} {{\n    type filter hook {hook} priority filter; policy accept;\n    \
                 oifname \"tun0\" accept\n    \
                 meta l4proto tcp ip daddr @v4 reject with tcp reset\n    \
                 ip daddr @v4 reject with icmpx admin-prohibited\n    \
                 meta l4proto tcp ip6 daddr @v6 reject with tcp reset\n    \
                 ip6 daddr @v6 reject with icmpx admin-prohibited\n    \
                 meta oiftype != 65534 meta l4proto tcp ip daddr @fake4 reject with tcp reset\n    \
                 meta oiftype != 65534 ip daddr @fake4 reject with icmpx admin-prohibited\n    \
                 meta oiftype != 65534 meta l4proto tcp ip6 daddr @fake6 reject with tcp reset\n    \
                 meta oiftype != 65534 ip6 daddr @fake6 reject with icmpx admin-prohibited\n  }}\n"
            )));
        }
        assert!(text.ends_with("}\n"));
    }

    #[test]
    fn no_tun_leaves_no_way_out() {
        let text = rules("", &["203.0.113.0/24"]);
        assert!(!text.contains("oifname"));
        assert!(text
            .contains("policy accept;\n    meta l4proto tcp ip daddr @v4 reject with tcp reset\n"));
    }

    #[test]
    fn empty_sets_omit_the_elements_line() {
        let text = rules("tun0", &[]);
        assert!(text.contains("set v4 { type ipv4_addr; flags interval; auto-merge; }"));
        assert!(text.contains("set v6 { type ipv6_addr; flags interval; auto-merge; }"));
        assert!(!text.contains("elements"));
    }

    #[test]
    fn addresses_are_masked_deduplicated_and_mapped_into_v4() {
        let addresses = normalize(&request(
            "tun0",
            &[
                "10.1.2.3/8",
                "10.0.0.0/8",
                "10.9.9.9/8",
                "::ffff:192.0.2.1",
                "192.0.2.1",
                "::ffff:198.51.100.77/120",
                "2001:db8::1/32",
                "2001:db8::/32",
                "::1",
            ],
        ))
        .unwrap();
        assert_eq!(
            addresses.v4,
            vec![
                (u32::from_be_bytes([10, 0, 0, 0]), 8),
                (u32::from_be_bytes([192, 0, 2, 1]), 32),
                (u32::from_be_bytes([198, 51, 100, 0]), 24),
            ]
        );
        assert_eq!(addresses.v6.len(), 2);
        let text = ruleset(
            &Scope::of(UID),
            "tun0",
            &addresses,
            &Addresses::default(),
            None,
        );
        assert!(text.contains("elements = { 10.0.0.0/8, 192.0.2.1, 198.51.100.0/24 }"));
        assert!(text.contains("elements = { ::1, 2001:db8::/32 }"));
    }

    #[test]
    fn zero_prefix_masks_everything() {
        let addresses = normalize(&request("tun0", &["1.2.3.4/0", "ffff::1/0"])).unwrap();
        assert_eq!(addresses.v4, vec![(0, 0)]);
        assert_eq!(addresses.v6, vec![(0, 0)]);
    }

    #[test]
    fn validation_rejects_bad_tun_names_entries_and_oversized_lists() {
        for tun in ["0123456789abcdef", "tun 0", "tun\"0", "tün", "a/b"] {
            assert!(normalize(&request(tun, &[])).is_err(), "{tun:?}");
        }
        for tun in ["", "t", "tun-0.x_Y", "012345678901234"] {
            assert!(normalize(&request(tun, &[])).is_ok(), "{tun:?}");
        }
        for entry in [
            "",
            "example.com",
            "1.2.3.4/33",
            "::1/129",
            "1.2.3.4/",
            "1.2.3.4/-1",
            "1.2.3.4/+1",
            "1.2.3/24",
            " 1.2.3.4",
            "1.2.3.4/8/8",
        ] {
            let error = normalize(&request("tun0", &["8.8.8.8", entry])).unwrap_err();
            assert!(error.contains(&format!("{entry:?}")), "{error}");
        }
        let many: Vec<String> = (0..=MAX_ADDRESSES)
            .map(|i| format!("10.0.{}.{}", i / 256, i % 256))
            .collect();
        let mut oversized = request("tun0", &[]);
        oversized.addresses = many.clone();
        assert!(normalize(&oversized).is_err());
        oversized.addresses = many[1..].to_vec();
        assert!(normalize(&oversized).is_ok());
        let mut bad_name = request("tun0", &[]);
        bad_name.names.full = vec!["a b".into()];
        assert!(normalize(&bad_name).is_err());
    }

    #[test]
    fn largest_valid_request_fits_the_route_body_limit() {
        let entry = "ffff:ffff:ffff:ffff:ffff:ffff:255.255.255.255/128";
        let per_name = MAX_NAME_BYTES_TOTAL / MAX_NAMES;
        let worst = "\"".repeat(per_name);
        let value = json!({
            "tun": "x".repeat(15),
            "addresses": vec![entry; MAX_ADDRESSES],
            "names": {"regex": vec![worst; MAX_NAMES]},
        });
        let body = serde_json::to_vec(&value).unwrap();
        assert!((body.len() as u64) < MAX_BODY_BYTES);
        let request: SiteLockRequest = serde_json::from_slice(&body).unwrap();
        assert!(normalize(&request).is_ok());
    }

    #[tokio::test]
    async fn put_applies_persists_and_reports_the_normalized_count() {
        let fixture = Fixture::new("put");
        let (status, body) = fixture
            .send(
                "PUT",
                Some(json!({"tun": "tun0", "addresses": ["10.0.0.1/8", "10.0.0.0/8", "2001:db8::1"]})),
            )
            .await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(body, json!({"active": true, "addresses": 2, "names": 0}));
        assert_eq!(fixture.fake.calls().len(), 1);
        let saved: Value =
            serde_json::from_slice(&fs::read(fixture.directory.join(STATE_FILE)).unwrap()).unwrap();
        assert_eq!(saved["tun"], "tun0");
        assert_eq!(saved["addresses"].as_array().unwrap().len(), 3);
        use std::os::unix::fs::PermissionsExt;
        let mode = fs::metadata(fixture.directory.join(STATE_FILE))
            .unwrap()
            .permissions()
            .mode();
        assert_eq!(mode & 0o777, 0o600);
        assert!(!fixture.directory.join("site-lock.json.tmp").exists());

        let listing = rules("tun0", &["10.0.0.0/8", "2001:db8::1"]);
        *fixture.fake.stored.lock().unwrap() = Some(listing.clone());
        let (status, body) = fixture.send("GET", None).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(
            body,
            json!({
                "active": true,
                "tun": "tun0",
                "addresses": 2,
                "names": 0,
                "fake": 0,
                "layer": "nftables",
                "problem": null,
                "table": "inet rainclash_sitelock_1000",
                "dnsQueue": 33768,
                "dnsFilter": false,
                "ruleset": listing,
            })
        );
    }

    #[tokio::test]
    async fn invalid_put_is_a_bad_request_and_changes_nothing() {
        let fixture = Fixture::new("invalid");
        let (status, body) = fixture
            .send("PUT", Some(json!({"tun": "tun0", "addresses": ["nope"]})))
            .await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        assert_eq!(body["code"], "invalidRequest");
        assert!(body["message"].as_str().unwrap().contains("nope"));
        assert!(fixture.fake.calls().is_empty());
        assert!(!fixture.directory.join(STATE_FILE).exists());
    }

    #[tokio::test]
    async fn nft_failures_are_reported_and_not_persisted() {
        let fixture = Fixture::with("failing", FakeNft::failing(NftError::Failed("boom".into())));
        let (status, body) = fixture
            .send("PUT", Some(json!({"tun": "tun0", "addresses": []})))
            .await;
        assert_eq!(status, StatusCode::INTERNAL_SERVER_ERROR);
        assert_eq!(
            (body["code"].as_str(), body["message"].as_str()),
            (Some("nftFailed"), Some("boom"))
        );
        assert!(!fixture.directory.join(STATE_FILE).exists());

        let fixture = Fixture::with("missing", FakeNft::failing(NftError::Missing));
        let (status, body) = fixture
            .send("PUT", Some(json!({"tun": "tun0", "addresses": []})))
            .await;
        assert_eq!(status, StatusCode::INTERNAL_SERVER_ERROR);
        assert_eq!(body["code"], "nftMissing");
    }

    #[tokio::test]
    async fn delete_removes_the_table_and_state_and_get_reports_inactive() {
        let fixture = Fixture::new("delete");
        fixture
            .send(
                "PUT",
                Some(json!({"tun": "tun0", "addresses": ["10.0.0.0/8"]})),
            )
            .await;
        let (status, body) = fixture.send("DELETE", None).await;
        assert_eq!((status, body), (StatusCode::OK, json!({"active": false})));
        assert_eq!(
            fixture.fake.calls().last().unwrap(),
            &delete_ruleset(&Scope::of(UID))
        );
        assert!(!fixture.directory.join(STATE_FILE).exists());
        let (_, body) = fixture.send("GET", None).await;
        assert_eq!(
            body,
            json!({
                "active": false,
                "tun": null,
                "addresses": 0,
                "names": 0,
                "fake": 0,
                "layer": "nftables",
                "problem": null,
                "table": "inet rainclash_sitelock_1000",
                "dnsQueue": 33768,
                "dnsFilter": false,
                "ruleset": null,
            })
        );
        let (status, _) = fixture.send("DELETE", None).await;
        assert_eq!(status, StatusCode::OK);
    }

    #[tokio::test]
    async fn delete_without_nft_succeeds_only_when_nothing_was_persisted() {
        let fixture = Fixture::with("delete-missing", FakeNft::failing(NftError::Missing));
        let (status, _) = fixture.send("DELETE", None).await;
        assert_eq!(status, StatusCode::OK);
        fs::write(
            fixture.directory.join(STATE_FILE),
            r#"{"tun":"tun0","addresses":[]}"#,
        )
        .unwrap();
        let (status, body) = fixture.send("DELETE", None).await;
        assert_eq!(
            (status, &body["code"]),
            (StatusCode::INTERNAL_SERVER_ERROR, &json!("nftMissing"))
        );
        assert!(fixture.directory.join(STATE_FILE).exists());
    }

    #[tokio::test]
    async fn endpoint_keeps_the_native_client_restrictions() {
        let fixture = Fixture::new("caller");
        let response = warp::test::request()
            .method("GET")
            .path("/site-lock")
            .header("origin", "https://example.com")
            .reply(&caller_routes_with(
                Caller::default(),
                fixture.service.clone(),
            ))
            .await;
        assert_eq!(response.status(), StatusCode::FORBIDDEN);
        let response = warp::test::request()
            .method("GET")
            .path("/site-lock")
            .reply(&caller_routes_with(
                Caller::default(),
                fixture.service.clone(),
            ))
            .await;
        assert_eq!(response.status(), StatusCode::OK);
    }

    #[test]
    fn restore_reapplies_the_persisted_request_without_rewriting_it() {
        let fixture = Fixture::new("restore");
        assert!(fixture.service.restore().is_ok());
        assert!(fixture.fake.calls().is_empty());
        fs::write(
            fixture.directory.join(STATE_FILE),
            r#"{"tun":"tun0","addresses":["10.0.0.0/8"]}"#,
        )
        .unwrap();
        fixture.service.restore().unwrap();
        let calls = fixture.fake.calls();
        assert_eq!(calls, vec![rules("tun0", &["10.0.0.0/8"])]);
    }

    #[test]
    fn restore_reports_nft_and_state_failures() {
        let fixture = Fixture::with(
            "restore-fail",
            FakeNft::failing(NftError::Failed("x".into())),
        );
        fs::write(
            fixture.directory.join(STATE_FILE),
            r#"{"tun":"tun0","addresses":[]}"#,
        )
        .unwrap();
        assert!(fixture.service.restore().is_err());
        fs::write(fixture.directory.join(STATE_FILE), "garbage").unwrap();
        assert!(fixture.service.restore().is_err());
    }

    #[test]
    fn heal_reapplies_a_persisted_lock_whose_table_is_missing_or_outdated() {
        let fixture = Fixture::new("heal");
        assert_eq!(fixture.service.heal(), Ok(false));
        fs::write(
            fixture.directory.join(STATE_FILE),
            r#"{"tun":"tun0","addresses":["10.0.0.0/8"]}"#,
        )
        .unwrap();
        let stored = rules("tun0", &["10.0.0.0/8"]);
        *fixture.fake.stored.lock().unwrap() = Some(stored);
        assert_eq!(fixture.service.heal(), Ok(false));
        assert!(fixture.fake.calls().is_empty());
        *fixture.fake.stored.lock().unwrap() = None;
        assert_eq!(fixture.service.heal(), Ok(true));
        assert_eq!(fixture.fake.calls(), vec![rules("tun0", &["10.0.0.0/8"])]);
    }

    // A policy applied before the TUN existed stores a table without the redirect, and
    // the revision never changes again, so only a heal can put the redirect in.
    #[test]
    fn heal_compares_only_the_redirect_the_stored_table_carries() {
        let fixture = Fixture::new("heal-redirect");
        fs::write(
            fixture.directory.join(STATE_FILE),
            r#"{"tun":"tun0","addresses":["10.0.0.0/8"],"names":{"suffix":["chatgpt.com"]}}"#,
        )
        .unwrap();
        let without = dns_rules("tun0", Some(CGROUP)).replace(
            "  chain dns_redirect {\n    type nat hook output priority 10; policy accept;\n    \
             meta nfproto ipv4 meta mark 0x5c1d dnat ip to 198.18.0.2\n  }\n",
            "",
        );
        assert!(!without.contains("dns_redirect"));
        // The fake nft runner never lists a TUN, so the render drops the redirect; what
        // the test holds is that a stored table lacking it is never taken for current.
        let redirect = dns_rules("tun0", Some(CGROUP));
        assert!(!same_ruleset(&without, &redirect));
        assert!(same_ruleset(&redirect, &redirect));
        let listed = "table inet t {\n  chain dns_redirect {\n    type nat hook output priority 10; policy accept;\n    meta mark 0x00005c1d dnat ip to 198.18.0.2\n  }\n}\n";
        assert!(same_ruleset(listed, &redirect));
    }

    #[test]
    fn clear_deletes_the_table_and_the_state_file() {
        let fixture = Fixture::new("clear");
        fs::write(fixture.directory.join(STATE_FILE), "{}").unwrap();
        fixture.service.clear().unwrap();
        assert_eq!(fixture.fake.calls(), vec![delete_ruleset(&Scope::of(UID))]);
        assert!(!fixture.directory.join(STATE_FILE).exists());
    }

    #[test]
    fn dns_ruleset_queues_off_tun_dns_before_the_nat_hooks() {
        let text = dns_rules("tun0", Some(CGROUP));
        let queue = "meta l4proto { tcp, udp } th dport 53 queue num 33768";
        let cgroup = format!(
            "socket cgroupv2 level 2 \"{CGROUP}\" meta l4proto {{ tcp, udp }} th dport 53 accept"
        );
        assert!(text.contains(&format!(
            "  chain dns_queue {{\n    type filter hook output priority mangle; policy accept;\n    \
             oifname \"lo\" accept\n    oifname \"tun0\" accept\n    {cgroup}\n    {queue}\n  }}\n"
        )));
        assert!(text.find("chain dns_queue").unwrap() < text.find("chain output").unwrap());
        assert!(text.contains(&format!(
            "  chain forward {{\n    type filter hook forward priority filter; policy accept;\n    \
             oifname \"tun0\" accept\n    {queue}\n    meta l4proto tcp ip daddr @v4 reject"
        )));
    }

    #[test]
    fn dns_ruleset_redirects_locked_queries_into_the_tun_and_drops_the_rest() {
        let text = dns_rules("tun0", Some(CGROUP));
        assert!(text.contains(
            "  chain dns_redirect {\n    type nat hook output priority 10; policy accept;\n    \
             meta nfproto ipv4 meta mark 0x5c1d dnat ip to 198.18.0.2\n  }\n"
        ));
        // The redirected packet now targets the fake range, which the output reject holds.
        assert!(text.contains(
            "    meta mark 0x5c1d ct status dnat accept\n    \
             meta l4proto tcp ip daddr @v4 reject with tcp reset\n"
        ));
        assert!(text.contains(
            "  chain dns_guard {\n    type filter hook postrouting priority 20; policy accept;\n    \
             meta mark 0x5c1d ct status dnat oifname \"tun0\" meta mark set 0 accept\n    \
             meta mark 0x5c1d drop\n  }\n"
        ));
        assert!(!dns_rules("tun0", None).contains("dns_redirect"));
        assert!(dns_rules("tun0", None).contains("dns_guard"));
        assert!(dns_rules("", Some(CGROUP)).contains(
            "  chain dns_guard {\n    type filter hook postrouting priority 20; policy accept;\n    \
             meta mark 0x5c1d drop\n  }\n"
        ));
        assert!(!dns_rules("", Some(CGROUP)).contains("dns_redirect"));
        assert!(!rules("tun0", &["10.0.0.0/8"]).contains("dns_"));
    }

    #[test]
    fn tun_peer_is_the_other_host_of_the_subnet() {
        let ip = |text: &str| u32::from(text.parse::<Ipv4Addr>().unwrap());
        let mask = |prefix: u8| v4_mask(prefix);
        assert_eq!(
            subnet_peer(ip("198.18.0.1"), mask(30)),
            Some(Ipv4Addr::new(198, 18, 0, 2))
        );
        assert_eq!(
            subnet_peer(ip("198.18.0.2"), mask(30)),
            Some(Ipv4Addr::new(198, 18, 0, 1))
        );
        assert_eq!(
            subnet_peer(ip("198.18.0.1"), mask(16)),
            Some(Ipv4Addr::new(198, 18, 0, 2))
        );
        assert_eq!(subnet_peer(ip("198.18.0.1"), mask(31)), None);
        assert_eq!(subnet_peer(ip("198.18.0.1"), mask(32)), None);
    }

    #[test]
    fn dns_ruleset_without_tun_or_cgroup_drops_those_lines() {
        let text = dns_rules("", None);
        assert!(text.contains("policy accept;\n    oifname \"lo\" accept\n    meta l4proto { tcp, udp } th dport 53 queue num 33768\n"));
        assert!(!text.contains("cgroupv2"));
        assert!(!text.contains("dnat ip to"));
        assert!(!text.contains("oifname \"tun"));
    }

    #[test]
    fn without_names_the_ruleset_has_no_queue_rules() {
        let text = rules("tun0", &["10.0.0.0/8"]);
        assert!(!text.contains("queue") && !text.contains("\"lo\""));
    }

    #[test]
    fn cgroup_path_comes_from_the_unified_hierarchy_line() {
        let contents = "1:name=x:/legacy\n0::/system.slice/rainclash-helper-1000.service\n";
        assert_eq!(cgroup_path(contents).as_deref(), Some(CGROUP));
        assert_eq!(cgroup_path("0::/\n"), None);
        assert_eq!(cgroup_path("1:cpu:/a\n"), None);
        assert_eq!(cgroup_path("0::/a\"b\n"), None);
    }

    #[tokio::test]
    async fn put_with_names_starts_the_queue_before_applying() {
        let fixture = Fixture::new("names");
        let request = named("tun0", &["chatgpt.com"]);
        let (status, body) = fixture
            .send("PUT", Some(serde_json::to_value(&request).unwrap()))
            .await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(body, json!({"active": true, "addresses": 1, "names": 1}));
        assert_eq!(*fixture.queue.starts.lock().unwrap(), vec![0]);
        {
            let matchers = fixture.queue.matchers.lock().unwrap();
            assert!(matchers[0].matches("api.chatgpt.com"));
            assert!(!matchers[0].matches("notchatgpt.com"));
        }
        assert!(fixture.fake.calls()[0].contains("queue num 33768"));
        let (_, body) = fixture.send("GET", None).await;
        assert_eq!(body["names"], 1);
        fixture.send("DELETE", None).await;
        assert!(!fixture
            .queue
            .matchers
            .lock()
            .unwrap()
            .last()
            .unwrap()
            .matches("chatgpt.com"));
    }

    #[tokio::test]
    async fn queue_bind_failure_is_reported_and_nothing_is_applied() {
        let fixture = Fixture::new("bind-fail");
        fixture.queue.fail.store(true, Ordering::SeqCst);
        let request = named("tun0", &["chatgpt.com"]);
        let (status, body) = fixture
            .send("PUT", Some(serde_json::to_value(&request).unwrap()))
            .await;
        assert_eq!(status, StatusCode::INTERNAL_SERVER_ERROR);
        assert_eq!(body["code"], "dnsFilterFailed");
        assert!(fixture.fake.calls().is_empty());
        assert!(!fixture.directory.join(STATE_FILE).exists());
    }

    #[tokio::test]
    async fn refused_ruleset_puts_the_previous_matcher_back() {
        let fixture = Fixture::new("names-rollback");
        let first = named("tun0", &["first.test"]);
        fixture
            .send("PUT", Some(serde_json::to_value(&first).unwrap()))
            .await;
        *fixture.fake.outcome.lock().unwrap() = Some(NftError::Failed("refused".into()));
        let second = named("tun0", &["second.test"]);
        let (status, _) = fixture
            .send("PUT", Some(serde_json::to_value(&second).unwrap()))
            .await;
        assert_ne!(status, StatusCode::OK);
        let matchers = fixture.queue.matchers.lock().unwrap();
        let current = matchers.last().unwrap();
        assert!(current.matches("first.test"));
        assert!(!current.matches("second.test"));
    }

    #[tokio::test]
    async fn pattern_the_filter_cannot_compile_is_refused_before_anything_changes() {
        let fixture = Fixture::new("names-bad-regex");
        let mut request = named("tun0", &["chatgpt.com"]);
        request.names.regex = vec!["\\Qliteral\\E".to_string()];
        let (status, body) = fixture
            .send("PUT", Some(serde_json::to_value(&request).unwrap()))
            .await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        assert_eq!(body["code"], "invalidRequest");
        assert!(fixture.fake.calls().is_empty());
        assert!(fixture.queue.matchers.lock().unwrap().is_empty());
        assert!(!fixture.directory.join(STATE_FILE).exists());
    }

    #[tokio::test]
    async fn put_without_names_never_touches_the_queue() {
        let fixture = Fixture::new("no-names");
        fixture.queue.fail.store(true, Ordering::SeqCst);
        let (status, _) = fixture
            .send("PUT", Some(json!({"tun": "tun0", "addresses": []})))
            .await;
        assert_eq!(status, StatusCode::OK);
    }

    #[test]
    fn restore_with_names_starts_the_queue_before_applying() {
        let fixture = Fixture::new("restore-names");
        let request = named("tun0", &["chatgpt.com"]);
        fs::write(
            fixture.directory.join(STATE_FILE),
            serde_json::to_vec(&request).unwrap(),
        )
        .unwrap();
        fixture.service.restore().unwrap();
        assert_eq!(*fixture.queue.starts.lock().unwrap(), vec![0]);
        assert_eq!(fixture.fake.calls().len(), 1);
        assert!(fixture.fake.calls()[0].contains("socket cgroupv2 level 2"));

        let failing = Fixture::new("restore-names-fail");
        failing.queue.fail.store(true, Ordering::SeqCst);
        fs::write(
            failing.directory.join(STATE_FILE),
            serde_json::to_vec(&request).unwrap(),
        )
        .unwrap();
        assert!(failing.service.restore().is_err());
        assert!(failing.fake.calls().is_empty());
    }

    #[test]
    fn unknown_name_kinds_are_rejected() {
        let body = json!({"tun": "tun0", "addresses": [], "names": {"glob": ["a"]}});
        assert!(serde_json::from_value::<SiteLockRequest>(body).is_err());
    }

    #[test]
    fn fake_ranges_get_their_own_sets_and_are_rejected_only_off_the_tun() {
        let mut request = request("tun0", &["203.0.113.0/24", "2001:db8::/32"]);
        request.fake = vec!["198.18.0.0/16".into(), "fc00::/18".into()];
        let text = ruleset(
            &Scope::of(UID),
            "tun0",
            &normalize(&request).unwrap(),
            &fake_prefixes(&request),
            None,
        );
        assert!(text.contains(
            "set v4 { type ipv4_addr; flags interval; auto-merge; elements = { 203.0.113.0/24 }; }"
        ));
        assert!(text.contains(
            "set fake4 { type ipv4_addr; flags interval; auto-merge; elements = { 198.18.0.0/16 }; }"
        ));
        assert!(text.contains(
            "set fake6 { type ipv6_addr; flags interval; auto-merge; elements = { fc00::/18 }; }"
        ));
        assert!(text.contains("    meta l4proto tcp ip daddr @v4 reject with tcp reset\n"));
        assert!(text.contains(
            "meta oiftype != 65534 meta l4proto tcp ip daddr @fake4 reject with tcp reset\n"
        ));
        assert!(text.contains(
            "meta oiftype != 65534 ip6 daddr @fake6 reject with icmpx admin-prohibited\n"
        ));
        assert!(!text.contains("oiftype != 65534 meta l4proto tcp ip daddr @v4"));
        assert!(!text.contains("oiftype != 65534 ip daddr @v4"));
        assert!(!text.contains("oiftype != 65534 ip6 daddr @v6"));
    }

    #[test]
    fn redirect_exemption_precedes_the_fake_range_rejects_in_output() {
        let text = dns_rules("tun0", Some(CGROUP));
        let output = text
            .split("  chain output {")
            .nth(1)
            .and_then(|rest| rest.split("  chain forward {").next())
            .unwrap();
        let exemption = output
            .find(&format!("meta mark {LOCKED_MARK:#x} ct status dnat accept"))
            .unwrap();
        assert!(exemption < output.find("@fake4 reject").unwrap());
    }

    #[test]
    fn fake_entries_count_toward_the_address_limit_and_must_parse() {
        let mut at_limit = request("tun0", &[]);
        at_limit.addresses = (0..MAX_ADDRESSES - 1)
            .map(|i| format!("10.0.{}.{}", i / 256, i % 256))
            .collect();
        at_limit.fake = vec!["198.18.0.0/16".into()];
        assert!(normalize(&at_limit).is_ok());
        at_limit.fake.push("198.19.0.0/16".into());
        assert!(normalize(&at_limit).is_err());

        let mut invalid = request("tun0", &[]);
        invalid.fake = vec!["example.com".into()];
        let error = normalize(&invalid).unwrap_err();
        assert!(error.contains("\"example.com\""), "{error}");
    }

    #[tokio::test]
    async fn state_saved_before_fake_ranges_restores_without_them() {
        let fixture = Fixture::new("old-state");
        fs::write(
            fixture.directory.join(STATE_FILE),
            r#"{"tun":"Meta","addresses":["203.0.113.0/24"]}"#,
        )
        .unwrap();
        fixture.service.restore().unwrap();
        assert_eq!(
            fixture.fake.calls(),
            vec![rules("Meta", &["203.0.113.0/24"])]
        );
    }

    #[tokio::test]
    async fn get_reports_the_stored_table_and_the_fake_count() {
        let fixture = Fixture::new("get-stored");
        fs::write(
            fixture.directory.join(STATE_FILE),
            r#"{"tun":"tun0","addresses":["10.0.0.0/8"],"fake":["198.18.0.0/16","fc00::/18"]}"#,
        )
        .unwrap();
        let listing = rules("tun0", &["10.0.0.0/8"]);
        *fixture.fake.stored.lock().unwrap() = Some(listing.clone());
        let (status, body) = fixture.send("GET", None).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(
            body,
            json!({
                "active": true,
                "tun": "tun0",
                "addresses": 1,
                "names": 0,
                "fake": 2,
                "layer": "nftables",
                "problem": null,
                "table": "inet rainclash_sitelock_1000",
                "dnsQueue": 33768,
                "dnsFilter": false,
                "ruleset": listing,
            })
        );
    }

    #[tokio::test]
    async fn get_reports_a_missing_nft_binary_as_a_problem_not_an_error() {
        let fixture = Fixture::new("get-missing-nft");
        fs::write(
            fixture.directory.join(STATE_FILE),
            r#"{"tun":"tun0","addresses":[]}"#,
        )
        .unwrap();
        *fixture.fake.stored_failure.lock().unwrap() = Some(NftError::Missing);
        let (status, body) = fixture.send("GET", None).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(body["active"], true);
        assert_eq!(body["problem"], "nftMissing");
        assert!(body["ruleset"].is_null());
    }

    #[tokio::test]
    async fn get_reports_a_persisted_lock_whose_table_is_absent() {
        let fixture = Fixture::new("get-absent");
        fs::write(
            fixture.directory.join(STATE_FILE),
            r#"{"tun":"tun0","addresses":[]}"#,
        )
        .unwrap();
        let (status, body) = fixture.send("GET", None).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(body["problem"], "nftFailed");
    }

    #[tokio::test]
    async fn get_reports_a_stopped_queue_when_names_are_locked() {
        let fixture = Fixture::new("get-queue-stopped");
        let request = named("tun0", &["chatgpt.com"]);
        fs::write(
            fixture.directory.join(STATE_FILE),
            serde_json::to_vec(&request).unwrap(),
        )
        .unwrap();
        *fixture.fake.stored.lock().unwrap() = Some(rules("tun0", &["203.0.113.0/24"]));
        let (status, body) = fixture.send("GET", None).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(body["problem"], "queueStopped");
        assert_eq!(body["dnsFilter"], false);
        assert_eq!(body["names"], 1);
    }

    #[test]
    fn readable_listing_shortens_long_element_lists() {
        let elements: Vec<String> = (1..=120).map(|i| format!("10.0.0.{i}")).collect();
        let listing = format!(
            "table inet t {{\n  set s {{ elements = {{ {} }}; }}\n}}\n",
            elements.join(", ")
        );
        let shown = readable_listing(&listing);
        assert!(shown.contains("10.0.0.1, 10.0.0.2, "));
        assert!(shown.contains("10.0.0.50, … 70 more"));
        assert!(!shown.contains("10.0.0.51"));
        assert!(shown.ends_with("}; }\n}\n"));
    }

    #[test]
    fn readable_listing_caps_the_text_at_64_kib() {
        let capped = readable_listing(&"x".repeat(70_000));
        assert!(capped.len() <= 64 * 1024);
        assert_eq!(capped.len(), MAX_LISTING_BYTES);
        let wide = readable_listing(&"é".repeat(40_000));
        assert!(wide.len() <= 64 * 1024);
        assert!(wide.chars().all(|c| c == 'é'));
    }
}

#[cfg(all(test, target_os = "linux"))]
mod work_tests {
    use super::*;
    use work_policy::{Command as Step, Coverage};

    struct PairedHost {
        service: Arc<SiteLockService>,
        witnesses: PathBuf,
        lost: Mutex<BTreeSet<(u64, String)>>,
        reads: std::sync::atomic::AtomicUsize,
        failures: Mutex<Vec<String>>,
    }

    impl PairedHost {
        async fn serve(
            self: Arc<Self>,
            request: warp::hyper::Request<warp::hyper::Body>,
        ) -> Result<warp::hyper::Response<warp::hyper::Body>, std::io::Error> {
            use warp::hyper::{Body, Method, Response};
            if request.uri().path() != "/work-policy" {
                return Ok(Response::builder().status(404).body(Body::empty()).unwrap());
            }
            let put = request.method() == Method::PUT;
            let body = warp::hyper::body::to_bytes(request.into_body())
                .await
                .map_err(std::io::Error::other)?;
            let host = self.clone();
            match tokio::task::spawn_blocking(move || host.advance(put, &body)).await {
                Ok(result) => result,
                Err(error) => {
                    self.failures.lock().unwrap().push(error.to_string());
                    Err(std::io::Error::other(error))
                }
            }
        }

        fn advance(
            &self,
            put: bool,
            body: &[u8],
        ) -> Result<warp::hyper::Response<warp::hyper::Body>, std::io::Error> {
            let status = if put {
                let command: Step = serde_json::from_slice(body).map_err(std::io::Error::other)?;
                self.service
                    .put_work(command)
                    .map_err(std::io::Error::other)?
            } else {
                self.reads.fetch_add(1, Ordering::AcqRel);
                let _guard = self.service.guard.lock().unwrap();
                self.service
                    .work_state()
                    .and_then(|state| self.service.work_status(state.as_ref()))
                    .map_err(std::io::Error::other)?
            };
            let phase = status["journal"]["phase"].as_str().unwrap_or("");
            let generation = status["journal"]["generation"].as_u64().unwrap_or(0);
            if put && (phase == "armed" || phase == "final" && generation < 3) {
                if phase == "armed" && generation == 1 {
                    super::super::site_lock_dns_udp::probe_reply_confinement(&self.witnesses);
                }
                probe_closed_system_dns(&self.witnesses);
                probe_system_dns(&self.witnesses, "personal.test", true);
            }
            if put
                && matches!(phase, "covered" | "final" | "open")
                && self
                    .lost
                    .lock()
                    .unwrap()
                    .insert((generation, phase.to_owned()))
            {
                return Err(std::io::Error::other(
                    "lab dropped an applied phase acknowledgement",
                ));
            }
            Ok(warp::hyper::Response::new(warp::hyper::Body::from(
                serde_json::to_vec(&status).unwrap(),
            )))
        }
    }

    #[test]
    #[ignore = "requires the isolated strict work lab and Core test executable"]
    fn work_runtime_kernel_pair() {
        use std::net::TcpListener;
        use warp::hyper::{
            service::{make_service_fn, service_fn},
            Server,
        };
        let mapping = fs::read_to_string("/proc/self/uid_map").unwrap();
        let fields: Vec<_> = mapping.split_whitespace().collect();
        assert!(fields.len() == 3 && fields[0] == "0" && fields[2] == "1");
        super::super::linux::validate_capabilities(
            &fs::read_to_string("/proc/self/status").unwrap(),
        )
        .unwrap();
        let directory = PathBuf::from(std::env::var("STRICT_WORK_LAB").unwrap());
        let core = PathBuf::from(std::env::var("STRICT_WORK_CORE_TEST").unwrap());
        assert!(core.is_absolute());
        let scope = Scope::of(17493);
        let cgroup = if own_cgroup().unwrap().starts_with("system.slice/") {
            "user.slice"
        } else {
            "system.slice"
        };
        let service = Arc::new(SiteLockService::with_dns(
            directory.join("paired-state"),
            scope.clone(),
            Box::new(SystemNft),
            SystemQueue::shared(scope.queue),
            Some(cgroup.into()),
        ));
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        listener.set_nonblocking(true).unwrap();
        let host = Arc::new(PairedHost {
            service,
            witnesses: directory,
            lost: Mutex::default(),
            reads: std::sync::atomic::AtomicUsize::new(0),
            failures: Mutex::default(),
        });
        let server_host = host.clone();
        let (stop, stopped) = tokio::sync::oneshot::channel::<()>();
        let server = thread::spawn(move || {
            tokio::runtime::Runtime::new()
                .unwrap()
                .block_on(async move {
                    let make = make_service_fn(move |_| {
                        let host = server_host.clone();
                        async move {
                            Ok::<_, Infallible>(service_fn(move |request| {
                                host.clone().serve(request)
                            }))
                        }
                    });
                    Server::from_tcp(listener)
                        .unwrap()
                        .serve(make)
                        .with_graceful_shutdown(async {
                            let _ = stopped.await;
                        })
                        .await
                        .unwrap();
                });
        });
        let output = Command::new(core)
            .args([
                "-test.run",
                "^TestWorkRuntimeNativeLab$",
                "-test.v",
                "-test.timeout",
                "60s",
            ])
            .env("STRICT_WORK_HELPER_ADDRESS", address.to_string())
            .output()
            .unwrap();
        let _ = stop.send(());
        server.join().unwrap();
        assert!(
            output.status.success(),
            "paired Core failed:\n{}\n{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        let failures = host.failures.lock().unwrap();
        assert!(failures.is_empty(), "phase probe failures: {failures:?}");
        assert_eq!(host.lost.lock().unwrap().len(), 9);
        assert!(host.reads.load(Ordering::Acquire) >= 12);
        eprintln!("{}", String::from_utf8_lossy(&output.stdout));
    }

    fn system_dns_query(suffix: &str) -> (String, Vec<u8>) {
        use std::time::{SystemTime, UNIX_EPOCH};
        let id = format!(
            "{:032x}",
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        );
        let mut query = vec![0, 7, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0];
        for label in std::iter::once(id.as_str()).chain(suffix.split('.')) {
            query.push(label.len() as u8);
            query.extend(label.bytes());
        }
        query.extend([0, 0, 1, 0, 1]);
        (id, query)
    }

    fn probe_closed_system_dns(directory: &Path) {
        use std::net::{SocketAddr, SocketAddrV6, UdpSocket};
        let interface = unsafe { libc::if_nametoindex(c"link3".as_ptr()) };
        assert_ne!(interface, 0);
        let scoped = SocketAddr::V6(SocketAddrV6::new(
            "fe80::53".parse().unwrap(),
            53,
            0,
            interface,
        ));
        for destination in [
            "192.0.2.14:53".parse().unwrap(),
            "[2001:db8:3::2]:53".parse().unwrap(),
            scoped,
        ] {
            let (id, query) = system_dns_query("work.test");
            let socket = UdpSocket::bind(if destination.is_ipv4() {
                "0.0.0.0:0"
            } else {
                "[::]:0"
            })
            .unwrap();
            socket
                .set_read_timeout(Some(Duration::from_millis(500)))
                .unwrap();
            socket.connect(destination).unwrap();
            socket.send(&query).unwrap();
            let mut reply = [0; 4096];
            if let Ok(size) = socket.recv(&mut reply) {
                assert!(
                    size >= 12 && reply[2] & 0x80 != 0 && reply[3] & 0xf != 0,
                    "closed work DNS returned a successful answer"
                );
            }
            for name in ["A", "B", "personal"] {
                assert!(
                    !fs::read_to_string(directory.join(format!("{name}.jsonl")))
                        .unwrap()
                        .contains(&id),
                    "closed work query reached {name}"
                );
            }
        }
    }

    fn probe_system_dns(dir: &Path, suffix: &str, allowed: bool) {
        use std::net::UdpSocket;
        let (id, query) = system_dns_query(suffix);
        let socket = UdpSocket::bind("0.0.0.0:0").unwrap();
        socket
            .set_read_timeout(Some(Duration::from_secs(if allowed { 3 } else { 1 })))
            .unwrap();
        socket.send_to(&query, "192.0.2.14:53").unwrap();
        let mut answer = [0; 512];
        let response = socket.recv_from(&mut answer);
        let witness = fs::read_to_string(dir.join("personal.jsonl")).unwrap();
        assert_eq!(
            response.is_ok(),
            allowed,
            "public resolver reply for {suffix} ({id}, witnessed={})",
            witness.contains(&id),
        );
        assert_eq!(
            witness.contains(&id),
            allowed,
            "public resolver saw {suffix}"
        );
    }

    fn probe_system_tcp_dns(dir: &Path) {
        use std::io::{Read, Write};
        use std::net::TcpStream;
        use std::os::fd::AsRawFd;
        use std::time::Instant;
        let mut stream = TcpStream::connect("192.0.2.14:53").unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(4)))
            .unwrap();
        stream
            .set_write_timeout(Some(Duration::from_secs(2)))
            .unwrap();
        let (personal_id, personal) = system_dns_query("personal.test");
        let mut frame = (personal.len() as u16).to_be_bytes().to_vec();
        frame.extend(personal);
        stream.write_all(&frame[..1]).unwrap();
        let deadline = Instant::now() + Duration::from_secs(1);
        loop {
            let mut info: libc::tcp_info = unsafe { std::mem::zeroed() };
            let mut size = std::mem::size_of_val(&info) as libc::socklen_t;
            let result = unsafe {
                libc::getsockopt(
                    stream.as_raw_fd(),
                    libc::IPPROTO_TCP,
                    libc::TCP_INFO,
                    &mut info as *mut _ as *mut libc::c_void,
                    &mut size,
                )
            };
            assert_eq!(result, 0);
            if info.tcpi_unacked == 0 {
                break;
            }
            assert!(
                Instant::now() < deadline,
                "TCP DNS prefix was not acknowledged before the remaining query"
            );
            thread::sleep(Duration::from_millis(10));
        }
        stream.write_all(&frame[1..]).unwrap();
        let mut prefix = [0; 2];
        stream.read_exact(&mut prefix).unwrap();
        let mut reply = vec![0; usize::from(u16::from_be_bytes(prefix))];
        stream.read_exact(&mut reply).unwrap();
        assert!(fs::read_to_string(dir.join("personal.jsonl"))
            .unwrap()
            .contains(&personal_id));
        let (work_id, work) = system_dns_query("a.work.test");
        stream
            .write_all(&(work.len() as u16).to_be_bytes())
            .unwrap();
        stream.write_all(&work).unwrap();
        assert!(
            stream.read_exact(&mut prefix).is_err(),
            "dead Core unexpectedly answered a work query"
        );
        assert!(
            !fs::read_to_string(dir.join("personal.jsonl"))
                .unwrap()
                .contains(&work_id),
            "a later work query in a personal TCP stream escaped"
        );
    }

    #[test]
    #[ignore = "requires the isolated strict work lab"]
    fn work_guard_kernel_readback_and_recovery() {
        let mapping = fs::read_to_string("/proc/self/uid_map").unwrap();
        let fields: Vec<_> = mapping.split_whitespace().collect();
        assert!(
            fields.len() == 3 && fields[0] == "0" && fields[2] == "1",
            "native work tests require the isolated user/network namespace"
        );
        let dir = PathBuf::from(std::env::var("STRICT_WORK_LAB").unwrap()).join("state");
        let tun = "rc-work-test";
        let interface_id = fs::read_to_string(format!("/sys/class/net/{tun}/ifindex"))
            .unwrap()
            .trim()
            .parse()
            .unwrap();
        let scope = Scope::of(17493);
        let queue = SystemQueue::shared(scope.queue);
        let witnesses = dir.parent().unwrap();
        let has_witness = witnesses.join("personal.ready").exists();
        let cgroup = if has_witness {
            Some(
                if own_cgroup().unwrap().starts_with("system.slice/") {
                    "user.slice"
                } else {
                    "system.slice"
                }
                .to_owned(),
            )
        } else {
            own_cgroup()
        };
        let service = || {
            SiteLockService::with_dns(
                dir.clone(),
                scope.clone(),
                Box::new(SystemNft),
                queue.clone(),
                cgroup.clone(),
            )
        };
        let mut service_instance = service();
        let a = Coverage {
            addresses: vec!["192.0.2.75/32".into()],
            suffixes: vec!["a.work.test".into()],
        };
        let b = Coverage {
            addresses: vec!["2001:db8::/64".into()],
            suffixes: vec!["b.work.test".into()],
        };
        let mut previous = Coverage::default();
        for (i, next) in [a.clone(), b, Coverage::default()].into_iter().enumerate() {
            let generation = i as u64 + 1;
            let transition = Transition {
                generation,
                tun: tun.into(),
                interface_id,
                resolver: "198.19.0.2".parse().unwrap(),
                a: previous.clone(),
                b: next.clone(),
                peer_digest: if next.empty() {
                    String::new()
                } else {
                    "a".repeat(64)
                },
            };
            let status = service_instance
                .put_work(Step::Prepared { transition })
                .unwrap();
            let digest = status["journal"]["digest"].as_str().unwrap().to_owned();
            assert!(dir.join(MARKER).is_file());
            assert!(service_instance
                .put_work(Step::Open {
                    generation,
                    digest: digest.clone()
                })
                .is_err());
            service_instance
                .put_work(Step::Covered {
                    generation,
                    digest: digest.clone(),
                })
                .unwrap();
            let replay = service_instance
                .put_work(Step::Covered {
                    generation,
                    digest: digest.clone(),
                })
                .unwrap();
            assert_eq!(replay["address"], true);
            assert_eq!(replay["dns"], true);
            if has_witness && i == 0 {
                probe_system_dns(witnesses, "personal.test", true);
                probe_system_dns(witnesses, "a.work.test", false);
                probe_system_tcp_dns(witnesses);
            }
            let work = service_instance.work_state().unwrap().unwrap();
            queue.set_matcher(Arc::default());
            assert_eq!(
                service_instance
                    .observed(&work, service_instance.load().unwrap())
                    .unwrap(),
                (true, false)
            );
            assert!(service_instance
                .put_work(Step::Armed {
                    generation,
                    digest: digest.clone()
                })
                .is_err());
            service_instance = service();
            service_instance.restore().unwrap();
            let personal = SiteLockRequest {
                tun: tun.into(),
                addresses: vec!["203.0.113.0/24".into()],
                ..Default::default()
            };
            assert_eq!(
                service_instance.put(personal.clone()).status(),
                StatusCode::OK
            );
            assert_eq!(service_instance.delete().status(), StatusCode::OK);
            assert_eq!(
                service_instance.observed(&work, None).unwrap(),
                (true, true)
            );
            SystemNft::run(&["flush", "chain", "inet", &scope.table, "forward"], None).unwrap();
            assert_eq!(
                service_instance.observed(&work, None).unwrap(),
                (false, false)
            );
            assert!(service_instance.heal().unwrap());
            service_instance
                .put_work(Step::Armed {
                    generation,
                    digest: digest.clone(),
                })
                .unwrap();
            assert_eq!(
                service_instance.put(personal.clone()).status(),
                StatusCode::OK
            );
            service_instance
                .put_work(Step::Final {
                    generation,
                    digest: digest.clone(),
                })
                .unwrap();
            service_instance
                .put_work(Step::Open { generation, digest })
                .unwrap();
            assert_eq!(dir.join(MARKER).exists(), !next.empty());
            assert_eq!(service_instance.load().unwrap(), Some(personal));
            previous = next;
        }
        let transition = Transition {
            generation: 4,
            tun: tun.into(),
            interface_id,
            resolver: "198.19.0.2".parse().unwrap(),
            a: Coverage::default(),
            b: a.clone(),
            peer_digest: "a".repeat(64),
        };
        let prepared = service_instance
            .put_work(Step::Prepared { transition })
            .unwrap();
        let digest = prepared["journal"]["digest"].as_str().unwrap().to_owned();
        service_instance
            .put_work(Step::Covered {
                generation: 4,
                digest,
            })
            .unwrap();
        assert!(Command::new("ip")
            .args(["link", "delete", tun])
            .status()
            .unwrap()
            .success());
        let off = Transition {
            generation: 5,
            tun: tun.into(),
            interface_id,
            resolver: "198.19.0.2".parse().unwrap(),
            a,
            b: Coverage::default(),
            peer_digest: String::new(),
        };
        let prepared = service_instance
            .put_work(Step::Prepared { transition: off })
            .unwrap();
        let digest = prepared["journal"]["digest"].as_str().unwrap().to_owned();
        let covered = service_instance
            .put_work(Step::Covered {
                generation: 5,
                digest: digest.clone(),
            })
            .unwrap();
        assert_eq!(covered["address"], true);
        assert_eq!(covered["dns"], true);
        if has_witness {
            probe_system_dns(witnesses, "personal.test", true);
            probe_system_dns(witnesses, "a.work.test", false);
        }
        service_instance
            .put_work(Step::Armed {
                generation: 5,
                digest: digest.clone(),
            })
            .unwrap();
        service_instance
            .put_work(Step::Final {
                generation: 5,
                digest: digest.clone(),
            })
            .unwrap();
        service_instance
            .put_work(Step::Open {
                generation: 5,
                digest,
            })
            .unwrap();
        assert!(!dir.join(MARKER).exists());
        assert!(service_instance.load().unwrap().is_some());
        service_instance = service();
        service_instance.restore().unwrap();
        assert!(!dir.join(MARKER).exists());
        let disabled = service_instance.work_state().unwrap().unwrap();
        assert_eq!(
            service_instance
                .observed(&disabled, service_instance.load().unwrap())
                .unwrap(),
            (true, true)
        );
    }
}
