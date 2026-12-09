use super::*;
use crate::service::work_policy::{Journal, Transition};
use serde::Deserialize;
use std::collections::BTreeMap;
use std::io::Read;
use std::os::windows::ffi::OsStringExt;
use std::os::windows::process::CommandExt;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};
use windows_sys::Win32::NetworkManagement::IpHelper::{
    GetIfEntry2, IF_TYPE_PROP_VIRTUAL, MIB_IF_ROW2,
};
use windows_sys::Win32::System::SystemInformation::GetSystemDirectoryW;

fn identifier(g: GUID) -> u128 {
    (u128::from(g.data1) << 96)
        | (u128::from(g.data2) << 80)
        | (u128::from(g.data3) << 64)
        | u128::from(u64::from_be_bytes(g.data4))
}

#[derive(PartialEq, Eq, PartialOrd, Ord)]
enum Condition {
    Interface(u64),
    Kind(u32),
    V4(u32, u32),
    V6([u8; 16], u8),
}

fn conditions(values: &[FWPM_FILTER_CONDITION0]) -> Result<Vec<Condition>, String> {
    let invalid = "unexpected WFP condition";
    let mut result = Vec::new();
    for c in values {
        if c.matchType != FWP_MATCH_EQUAL {
            return Err(invalid.into());
        }
        let key = identifier(c.fieldKey);
        let value = &c.conditionValue;
        // WFP owns these values for the life of its enumerated filter.
        let item = unsafe {
            match value.r#type {
                FWP_UINT64 if key == identifier(FWPM_CONDITION_IP_LOCAL_INTERFACE) => {
                    Condition::Interface(*value.Anonymous.uint64.as_ref().ok_or(invalid)?)
                }
                FWP_UINT32 if key == identifier(FWPM_CONDITION_INTERFACE_TYPE) => {
                    Condition::Kind(value.Anonymous.uint32)
                }
                FWP_V4_ADDR_MASK if key == identifier(FWPM_CONDITION_IP_REMOTE_ADDRESS) => {
                    let v = value.Anonymous.v4AddrMask.as_ref().ok_or(invalid)?;
                    Condition::V4(v.addr, v.mask)
                }
                FWP_V6_ADDR_MASK if key == identifier(FWPM_CONDITION_IP_REMOTE_ADDRESS) => {
                    let v = value.Anonymous.v6AddrMask.as_ref().ok_or(invalid)?;
                    Condition::V6(v.addr, v.prefixLength)
                }
                _ => return Err(invalid.into()),
            }
        };
        result.push(item);
    }
    result.sort();
    Ok(result)
}

fn filters_hold(engine: &Engine, plan: &FilterPlan, luid: Option<u64>) -> Result<bool, String> {
    let mut wanted = Vec::new();
    Engine::visit_filters(plan, luid, |layer, permit, items| {
        wanted.push((identifier(layer), permit, conditions(items)?));
        Ok(())
    })?;
    let mut actual = Vec::new();
    for layer in LAYERS {
        for id in engine.filters(layer)? {
            let mut filter = null_mut();
            unsafe {
                check(
                    FwpmFilterGetById0(engine.0, id, &mut filter),
                    "reading a work filter",
                )?;
                let read = (|| {
                    let f = filter.as_ref().ok_or("empty WFP filter")?;
                    let permit = f.action.r#type == FWP_ACTION_PERMIT;
                    if (!permit && f.action.r#type != FWP_ACTION_BLOCK)
                        || f.flags != FWPM_FILTER_FLAG_PERSISTENT
                        || identifier(f.subLayerKey) != identifier(SITE_LOCK.sublayer)
                        || identifier(f.layerKey) != identifier(layer)
                        || f.weight.r#type != FWP_UINT8
                        || f.weight.Anonymous.uint8
                            != if permit { PERMIT_WEIGHT } else { BLOCK_WEIGHT }
                        || f.filterCondition.is_null()
                        || f.numFilterConditions as usize > CONDITIONS_PER_FILTER
                    {
                        return Err("unexpected work filter".into());
                    }
                    let values = std::slice::from_raw_parts(
                        f.filterCondition,
                        f.numFilterConditions as usize,
                    );
                    Ok::<_, String>((identifier(layer), permit, conditions(values)?))
                })();
                FwpmFreeMemory0((&mut filter as *mut *mut FWPM_FILTER0).cast());
                actual.push(read?);
            }
        }
    }
    actual.sort();
    wanted.sort();
    Ok(actual == wanted)
}

#[derive(Deserialize)]
struct EffectiveRule {
    names: Vec<String>,
    servers: Vec<String>,
    direct: bool,
}

fn effective_rules() -> Result<Vec<EffectiveRule>, String> {
    const SCRIPT: &str = r#"
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$env:PSModulePath = "$PSHOME\Modules"
Import-Module "$PSHOME\Modules\DnsClient\DnsClient.psd1"
$rules = @(Get-DnsClientNrptPolicy -Effective | ForEach-Object {
    @{ names = @($_.Namespace); servers = @($_.NameServers | Where-Object { $_ }); direct = ($_.DirectAccessEnabled -eq $true) }
})
ConvertTo-Json -Compress -Depth 4 -InputObject $rules
"#;
    let mut buffer = [0u16; 512];
    let n = unsafe { GetSystemDirectoryW(buffer.as_mut_ptr(), buffer.len() as u32) } as usize;
    if n == 0 || n >= buffer.len() {
        return Err("Windows system directory unavailable".into());
    }
    let system = PathBuf::from(std::ffi::OsString::from_wide(&buffer[..n]));
    let mut child = Command::new(system.join(r"WindowsPowerShell\v1.0\powershell.exe"))
        .current_dir(system)
        .creation_flags(0x08000000)
        .args([
            "-NoLogo",
            "-NoProfile",
            "-NonInteractive",
            "-Command",
            SCRIPT,
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| e.to_string())?;
    let output = child.stdout.take().ok_or("missing NRPT output")?;
    const LIMIT: u64 = 8 << 20;
    let reader = std::thread::spawn(move || {
        let mut bytes = Vec::new();
        output
            .take(LIMIT + 1)
            .read_to_end(&mut bytes)
            .map(|_| bytes)
    });
    let deadline = Instant::now() + Duration::from_secs(8);
    loop {
        match child.try_wait() {
            Ok(Some(status)) if status.success() => break,
            Ok(None) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(20)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return Err("effective NRPT query failed".into());
            }
        }
    }
    let bytes = reader
        .join()
        .map_err(|_| "NRPT reader failed")?
        .map_err(|e| e.to_string())?;
    if bytes.len() as u64 > LIMIT {
        return Err("effective NRPT exceeds limit".into());
    }
    serde_json::from_slice(&bytes).map_err(|e| e.to_string())
}

fn rules_hold(names: &[String], resolver: Ipv4Addr) -> Result<bool, String> {
    let expected: BTreeSet<_> = names.iter().map(String::as_str).collect();
    let server = resolver.to_string();
    let mut found = BTreeSet::new();
    for rule in effective_rules()? {
        for name in rule.names {
            let name = name.trim_end_matches('.').to_ascii_lowercase();
            let mut suffix = name.trim_start_matches('.');
            let mut relevant = expected.contains(name.as_str());
            while let Some((_, tail)) = suffix.split_once('.') {
                suffix = tail;
                if expected.contains(format!(".{suffix}").as_str()) {
                    relevant = true;
                    break;
                }
            }
            if relevant && (rule.direct || rule.servers.as_slice() != std::slice::from_ref(&server))
            {
                return Ok(false);
            }
            if expected.contains(name.as_str()) {
                found.insert(name);
            }
        }
    }
    Ok(found.len() == expected.len())
}

fn matching_tun(work: &Transition) -> Option<u64> {
    let luid = tun_luid(&work.tun)?;
    let mut row: MIB_IF_ROW2 = unsafe { zeroed() };
    row.InterfaceLuid.Value = luid;
    if unsafe { GetIfEntry2(&mut row) } != ERROR_SUCCESS
        || row.Type != IF_TYPE_PROP_VIRTUAL
        || row.OperStatus != windows_sys::Win32::NetworkManagement::Ndis::IfOperStatusUp
    {
        return None;
    }
    let (address, bits) = tun_address(luid)?;
    (luid == work.interface_id
        && crate::service::site_lock::subnet_peer(address, v4_mask(bits)) == Some(work.resolver))
    .then_some(luid)
}

pub(super) fn prepare(work: &Transition) -> Result<(), String> {
    if !work.b.empty() {
        matching_tun(work).ok_or("work TUN identity or resolver changed")?;
    }
    Engine::open(&SITE_LOCK)?.count()?;
    effective_rules().map(drop)
}

fn plan(request: &SiteLockRequest, addresses: &Addresses, resolver: Ipv4Addr) -> FilterPlan {
    FilterPlan::new(
        addresses,
        (!namespaces(request).is_empty()).then_some(resolver),
    )
    .with_fake(&fake_prefixes(request))
}

pub(super) fn apply(
    work: &Journal,
    request: &SiteLockRequest,
    addresses: &Addresses,
) -> Result<(), String> {
    let (luid, resolver) = target(work, request);
    Engine::open(&SITE_LOCK)?.apply(&plan(request, addresses, resolver), luid)?;
    let names = namespaces(request);
    let policy = policy_rules()?;
    stable_rules(LOCAL_RULES, &names, resolver)?;
    if policy {
        stable_rules(POLICY_RULES, &names, resolver)?;
    } else if ours(POLICY_RULES)? > 0 {
        drop_policy_rules()?;
    }
    notify(policy);
    Ok(())
}

fn target(work: &Journal, request: &SiteLockRequest) -> (Option<u64>, Ipv4Addr) {
    if work.final_off() {
        let luid = tun_luid(&request.tun);
        (luid, resolver(luid.and_then(tun_address)))
    } else {
        (matching_tun(&work.transition), work.transition.resolver)
    }
}

pub(super) fn layers(work: &Journal, request: &SiteLockRequest) -> Result<(bool, bool), String> {
    let (luid, resolver) = target(work, request);
    if luid.is_none() && !work.transition.b.empty() {
        return Ok((false, false));
    }
    let addresses = crate::service::site_lock::normalize(request)?;
    let address = filters_hold(
        &Engine::open(&SITE_LOCK)?,
        &plan(request, &addresses, resolver),
        luid,
    )?;
    Ok((address, rules_hold(&namespaces(request), resolver)?))
}

fn stable_rules(base: &str, names: &[String], resolver: Ipv4Addr) -> Result<(), String> {
    let before: BTreeSet<_> = rule_keys(base)?
        .unwrap_or_default()
        .into_iter()
        .filter(|k| k.starts_with(RULE_PREFIX))
        .collect();
    let mut wanted = BTreeMap::new();
    for chunk in names.chunks(NAMES_PER_RULE) {
        use sha2::{Digest, Sha256};
        let sum =
            Sha256::digest(serde_json::to_vec(&(resolver, chunk)).map_err(|e| e.to_string())?);
        let id =
            u64::from_be_bytes([0, 0, sum[0], sum[1], sum[2], sum[3], sum[4], sum[5]]) as usize;
        let key = rule_key(id);
        if wanted.insert(key, chunk).is_some() {
            return Err("conflicting work NRPT identifiers".into());
        }
    }
    // Install every replacement before removing namespaces previously held by A.
    for (key, chunk) in &wanted {
        write_rule(base, key, chunk, resolver)?;
    }
    for key in before {
        if !wanted.contains_key(&key) {
            delete_key(&format!(r"{base}\{key}"))?;
        }
    }
    Ok(())
}
