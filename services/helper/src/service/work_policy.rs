use super::site_lock::{validate_tun, write_atomic, SiteLockRequest};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::fs;
use std::io::{self, Read};
use std::net::{IpAddr, Ipv4Addr};
#[cfg(unix)]
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;

pub(super) const MARKER: &str = "work-recovery-required";
const FILE: &str = "work-policy.json";
pub(super) const MAX_BODY: u64 = 2 * 1024 * 1024;

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Coverage {
    pub addresses: Vec<String>,
    pub suffixes: Vec<String>,
}

impl Coverage {
    pub fn empty(&self) -> bool {
        self.addresses.is_empty() && self.suffixes.is_empty()
    }

    pub fn union(&self, other: &Self) -> Self {
        let mut addresses = self.addresses.clone();
        addresses.extend_from_slice(&other.addresses);
        addresses.sort_unstable();
        addresses.dedup();
        let mut suffixes = self.suffixes.clone();
        suffixes.extend_from_slice(&other.suffixes);
        suffixes.sort_unstable();
        suffixes.dedup();
        Self {
            addresses,
            suffixes,
        }
    }

    fn validate(&self) -> Result<(), String> {
        for prefix in &self.addresses {
            let valid = prefix.split_once('/').is_some_and(|(ip, bits)| {
                let Ok(ip) = ip.parse::<IpAddr>() else {
                    return false;
                };
                bits.parse::<u8>().is_ok_and(|n| match ip {
                    IpAddr::V4(_) => n <= 32,
                    IpAddr::V6(v6) => v6.to_ipv4_mapped().is_none() && n <= 128,
                })
            });
            if !valid {
                return Err("invalid work CIDR".into());
            }
        }
        for suffix in &self.suffixes {
            if suffix.len() > 253
                || !suffix.split('.').all(|label| {
                    !label.is_empty()
                        && label.len() <= 63
                        && !label.starts_with('-')
                        && !label.ends_with('-')
                        && label
                            .bytes()
                            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
                })
            {
                return Err("expected an ASCII DNS suffix in canonical form".into());
            }
        }
        Ok(())
    }

    fn add_to(&self, request: &mut SiteLockRequest) {
        request.addresses.extend_from_slice(&self.addresses);
        request.names.suffix.extend_from_slice(&self.suffixes);
    }
}

#[derive(Debug, Copy, Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) enum Phase {
    Prepared,
    Covering,
    Covered,
    Armed,
    Committing,
    Final,
    Open,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct Transition {
    pub generation: u64,
    pub tun: String,
    pub interface_id: u64,
    pub resolver: Ipv4Addr,
    pub a: Coverage,
    pub b: Coverage,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub peer_digest: String,
}

impl Transition {
    pub fn validate(&self) -> Result<(), String> {
        validate_tun(&self.tun)?;
        if self.generation == 0
            || self.interface_id == 0
            || self.resolver.is_unspecified()
            || self.resolver.is_multicast()
            || self.tun.is_empty()
            || self.a.empty() && self.b.empty()
        {
            return Err("invalid work generation, interface or coverage".into());
        }
        self.a.validate()?;
        self.b.validate()?;
        if self.b.empty() && !self.peer_digest.is_empty()
            || !self.b.empty()
                && (self.peer_digest.len() != 64
                    || !self
                        .peer_digest
                        .bytes()
                        .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)))
        {
            return Err("invalid public work peer binding".into());
        }
        Ok(())
    }

    fn digest(&self) -> String {
        format!(
            "{:x}",
            Sha256::digest(serde_json::to_vec(self).expect("public work transition serializes"))
        )
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Journal {
    #[serde(flatten)]
    pub transition: Transition,
    pub phase: Phase,
    pub digest: String,
}

impl Journal {
    pub(super) fn validate(&self) -> Result<(), String> {
        self.transition.validate()?;
        if self.digest != self.transition.digest() {
            return Err("invalid work journal digest".into());
        }
        Ok(())
    }
    pub fn new(transition: Transition) -> Result<Self, String> {
        transition.validate()?;
        let digest = transition.digest();
        Ok(Self {
            transition,
            phase: Phase::Prepared,
            digest,
        })
    }

    pub fn off(&self) -> bool {
        self.phase == Phase::Open && self.transition.b.empty()
    }

    pub fn final_off(&self) -> bool {
        self.transition.b.empty()
            && matches!(self.phase, Phase::Committing | Phase::Final | Phase::Open)
    }

    pub fn compose(
        &self,
        personal: Option<SiteLockRequest>,
    ) -> Result<Option<SiteLockRequest>, String> {
        if (self.phase == Phase::Prepared && self.transition.a.empty())
            || self.transition.b.empty()
                && matches!(self.phase, Phase::Committing | Phase::Final | Phase::Open)
        {
            return Ok(personal);
        }
        if personal
            .as_ref()
            .is_some_and(|p| p.tun != self.transition.tun)
        {
            return Err("personal guard refers to a different work TUN".into());
        }
        let mut effective = personal.unwrap_or_default();
        effective.tun.clone_from(&self.transition.tun);
        if matches!(
            self.phase,
            Phase::Prepared | Phase::Covering | Phase::Covered | Phase::Armed
        ) {
            self.transition.a.add_to(&mut effective);
        }
        if self.phase != Phase::Prepared {
            self.transition.b.add_to(&mut effective);
        }
        effective.addresses.sort_unstable();
        effective.addresses.dedup();
        effective.names.suffix.sort_unstable();
        effective.names.suffix.dedup();
        Ok(Some(effective))
    }

    pub fn load(directory: &Path) -> Result<Option<Self>, String> {
        if !directory.is_absolute() {
            return Err("work journal directory unavailable".into());
        }
        let marked = match fs::symlink_metadata(directory.join(MARKER)) {
            Ok(info) if info.is_file() => true,
            Err(e) if e.kind() == io::ErrorKind::NotFound => false,
            _ => return Err("invalid work recovery marker".into()),
        };
        let mut bytes = Vec::new();
        let mut options = fs::OpenOptions::new();
        options.read(true);
        #[cfg(target_os = "linux")]
        options.custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
        match options.open(directory.join(FILE)) {
            Err(e) if !marked && e.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(format!("work recovery journal unavailable: {e}")),
            Ok(file) if !file.metadata().map_err(|e| e.to_string())?.is_file() => {
                return Err("invalid work journal file".into())
            }
            Ok(file) => file
                .take(MAX_BODY + 1)
                .read_to_end(&mut bytes)
                .map_err(|e| e.to_string())?,
        };
        if bytes.len() as u64 > MAX_BODY {
            return Err("work journal exceeds size limit".into());
        }
        let journal: Self = serde_json::from_slice(&bytes).map_err(|e| e.to_string())?;
        journal.transition.validate()?;
        if journal.digest != journal.transition.digest()
            || !marked && !journal.off() && journal.phase != Phase::Prepared
        {
            return Err("inconsistent work recovery state".into());
        }
        Ok(Some(journal))
    }

    pub fn persist(&self, directory: &Path) -> Result<(), String> {
        let bytes = serde_json::to_vec(self).map_err(|e| e.to_string())?;
        if bytes.len() as u64 > MAX_BODY {
            return Err("work journal exceeds size limit".into());
        }
        write_atomic(directory, FILE, &bytes).map_err(|e| e.to_string())
    }
}

#[derive(Deserialize)]
#[serde(tag = "phase", rename_all = "camelCase", deny_unknown_fields)]
pub(super) enum Command {
    Prepared { transition: Transition },
    Covered { generation: u64, digest: String },
    Armed { generation: u64, digest: String },
    Final { generation: u64, digest: String },
    Open { generation: u64, digest: String },
}

pub(super) fn require_disabled(directory: &Path) -> Result<(), String> {
    match fs::symlink_metadata(directory.join(MARKER)) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(e.to_string()),
        Ok(_) => Err("confirmed work deactivation is required before removing Helper".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    const FIXTURE: &str = r#"{"generation":7,"tun":"RainClash","interfaceId":9,"resolver":"198.19.0.2","a":{"addresses":["192.0.2.0/24"],"suffixes":["a.work.test"]},"b":{"addresses":["2001:db8::/64"],"suffixes":["b.work.test"]},"peerDigest":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","phase":"armed","digest":"6c419242f5bb7f27edca5abfb6669d22ac6ec1d90a9f8f06e36ecdcffea08715"}"#;

    struct Directory(std::path::PathBuf);

    impl Directory {
        fn new() -> Self {
            static SERIAL: AtomicU64 = AtomicU64::new(0);
            let path = std::env::temp_dir().join(format!(
                "rain-work-journal-{}-{}",
                std::process::id(),
                SERIAL.fetch_add(1, Ordering::Relaxed)
            ));
            fs::create_dir(&path).unwrap();
            Self(path)
        }
    }

    impl Drop for Directory {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn work_journal_matches_native_core_contract() {
        let journal: Journal = serde_json::from_str(FIXTURE).unwrap();
        assert_eq!(journal.transition.digest(), journal.digest);
        journal.transition.validate().unwrap();
        let dir = Directory::new();
        journal.persist(&dir.0).unwrap();
        assert!(Journal::load(&dir.0).is_err());
        write_atomic(&dir.0, MARKER, b"1\n").unwrap();
        let loaded = Journal::load(&dir.0).unwrap().unwrap();
        assert_eq!(loaded.transition, journal.transition);
        assert_eq!(loaded.phase, Phase::Armed);
        assert!(require_disabled(&dir.0).is_err());
    }

    #[test]
    fn work_peer_binding_is_required_and_covered_by_the_digest() {
        let journal: Journal = serde_json::from_str(FIXTURE).unwrap();
        for binding in [String::new(), "a".repeat(63), "A".repeat(64)] {
            let mut transition = journal.transition.clone();
            transition.peer_digest = binding;
            assert!(transition.validate().is_err());
        }
        let mut changed = journal.transition.clone();
        changed.peer_digest = "b".repeat(64);
        changed.validate().unwrap();
        assert_ne!(changed.digest(), journal.digest);
        changed.b = Coverage::default();
        assert!(changed.validate().is_err());
        changed.peer_digest.clear();
        changed.validate().unwrap();
    }

    #[test]
    fn work_recovery_never_turns_corrupt_state_into_empty_policy() {
        let dir = Directory::new();
        assert!(Journal::load(&dir.0).unwrap().is_none());
        write_atomic(&dir.0, MARKER, b"1\n").unwrap();
        assert!(Journal::load(&dir.0).is_err());
        for value in [
            FIXTURE.replace("192.0.2.0/24", "0.0.0.0/0"),
            FIXTURE.replace("198.19.0.2", "198.19.0.3"),
            FIXTURE.replace("armed", "unknown"),
            FIXTURE[..FIXTURE.len() - 1].into(),
            " ".repeat(MAX_BODY as usize + 1),
        ] {
            write_atomic(&dir.0, FILE, value.as_bytes()).unwrap();
            assert!(Journal::load(&dir.0).is_err());
        }
    }

    #[test]
    fn interrupted_prepare_preserves_a_and_final_commit_releases_only_a() {
        let mut journal: Journal = serde_json::from_str(FIXTURE).unwrap();
        let dir = Directory::new();
        journal.phase = Phase::Prepared;
        journal.persist(&dir.0).unwrap();
        let loaded = Journal::load(&dir.0).unwrap().unwrap();
        let prepared = loaded.compose(None).unwrap().unwrap();
        assert_eq!(prepared.addresses, journal.transition.a.addresses);
        assert_eq!(prepared.names.suffix, journal.transition.a.suffixes);
        let personal = SiteLockRequest {
            tun: journal.transition.tun.clone(),
            addresses: vec!["203.0.113.0/24".into()],
            ..Default::default()
        };
        for phase in [Phase::Covering, Phase::Covered, Phase::Armed] {
            journal.phase = phase;
            let union = journal.compose(Some(personal.clone())).unwrap().unwrap();
            assert_eq!(union.addresses.len(), 3);
            assert_eq!(union.names.suffix.len(), 2);
        }
        for phase in [Phase::Committing, Phase::Final, Phase::Open] {
            journal.phase = phase;
            let final_state = journal.compose(Some(personal.clone())).unwrap().unwrap();
            assert_eq!(final_state.addresses.len(), 2);
            assert_eq!(final_state.names.suffix, journal.transition.b.suffixes);
        }
        journal.transition.b = Coverage::default();
        assert!(journal.off());
        assert_eq!(
            journal.compose(Some(personal.clone())).unwrap(),
            Some(personal)
        );
    }

    #[test]
    fn work_requires_portable_suffixes_and_both_address_families() {
        let mut journal: Journal = serde_json::from_str(FIXTURE).unwrap();
        for suffix in [
            "",
            "A.test",
            "a.test.",
            "-a.test",
            "a-.test",
            "a..test",
            "работа.test",
        ] {
            journal.transition.b.suffixes = vec![suffix.into()];
            assert!(journal.transition.validate().is_err(), "{suffix}");
        }
        journal.transition.b.suffixes = vec!["xn--80aac6chp.test".into()];
        journal.transition.validate().unwrap();
        journal.transition.b.addresses = vec!["::ffff:192.0.2.0/120".into()];
        assert!(journal.transition.validate().is_err());
    }
}
