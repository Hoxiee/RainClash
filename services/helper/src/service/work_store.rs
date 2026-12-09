use super::work_policy::Journal;
use once_cell::sync::Lazy;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::fs::{self, File, OpenOptions};
use std::io;
use std::os::fd::{AsRawFd, FromRawFd};
use std::os::unix::fs::{FileExt, MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::sync::Mutex;

const BODY: usize = 2 * 1024 * 1024;
const HEADER: usize = 96;
const SLOT: usize = BODY + HEADER;
const MAGIC: &[u8; 8] = b"RCWORK01";
static WRITER: Lazy<Mutex<Option<File>>> = Lazy::new(|| Mutex::new(None));

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Stored {
    journal: Option<Journal>,
    writer: Option<Writer>,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Writer {
    pid: u32,
    started: u64,
}

fn identity() -> io::Result<Writer> {
    let stat = fs::read_to_string("/proc/self/stat")?;
    let fields = stat
        .rsplit_once(')')
        .ok_or_else(|| io::Error::other("invalid process identity"))?
        .1;
    let started = fields
        .split_whitespace()
        .nth(19)
        .ok_or_else(|| io::Error::other("missing process identity"))?
        .parse()
        .map_err(io::Error::other)?;
    Ok(Writer {
        pid: std::process::id(),
        started,
    })
}

pub(super) fn path(uid: u32) -> PathBuf {
    PathBuf::from(format!("/var/lib/rainclash-helper/{uid}/recovery-state"))
}

fn header(sequence: u64, phase: u64, data: &[u8]) -> [u8; HEADER] {
    let mut value = [0u8; HEADER];
    value[..8].copy_from_slice(MAGIC);
    value[8..16].copy_from_slice(&sequence.to_le_bytes());
    value[16..24].copy_from_slice(&phase.to_le_bytes());
    value[24..32].copy_from_slice(&(data.len() as u64).to_le_bytes());
    value[32..64].copy_from_slice(&Sha256::digest(data));
    let digest = Sha256::digest(&value[..64]);
    value[64..96].copy_from_slice(&digest);
    value
}

struct Record {
    sequence: u64,
    index: usize,
    data: Vec<u8>,
}

fn read_record(file: &File) -> io::Result<Record> {
    let invalid = || io::Error::new(io::ErrorKind::InvalidData, "invalid protected work record");
    if file.metadata()?.len() != (2 * SLOT) as u64 {
        return Err(invalid());
    }
    let mut latest: Option<Record> = None;
    let mut sequences = Vec::new();
    for index in 0..2 {
        let mut bytes = [0u8; HEADER];
        file.read_exact_at(&mut bytes, (index * SLOT) as u64)?;
        if &bytes[..8] != MAGIC || Sha256::digest(&bytes[..64]).as_slice() != &bytes[64..] {
            return Err(invalid());
        }
        let integer =
            |start| u64::from_le_bytes(bytes[start..start + 8].try_into().expect("header field"));
        let sequence = integer(8);
        let phase = integer(16);
        let length = integer(24);
        if sequence == 0 || length > BODY as u64 || ![1, 2].contains(&phase) {
            return Err(invalid());
        }
        sequences.push((sequence, phase));
        if phase == 1 {
            continue;
        }
        let mut data = vec![0u8; length as usize];
        file.read_exact_at(&mut data, (index * SLOT + HEADER) as u64)?;
        if Sha256::digest(&data).as_slice() != &bytes[32..64] {
            return Err(invalid());
        }
        if latest.as_ref().is_none_or(|old| old.sequence < sequence) {
            latest = Some(Record {
                sequence,
                index,
                data,
            });
        }
    }
    let latest = latest.ok_or_else(invalid)?;
    if sequences[0].0 == sequences[1].0
        || sequences
            .iter()
            .any(|&(sequence, phase)| phase == 1 && sequence <= latest.sequence)
    {
        return Err(invalid());
    }
    Ok(latest)
}

fn write_record(file: &File, index: usize, sequence: u64, data: &[u8]) -> io::Result<()> {
    if data.len() > BODY {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "work record too large",
        ));
    }
    let offset = (index * SLOT) as u64;
    file.write_all_at(&header(sequence, 1, data), offset)?;
    file.sync_all()?;
    file.write_all_at(data, offset + HEADER as u64)?;
    file.sync_all()?;
    file.write_all_at(&header(sequence, 2, data), offset)?;
    file.sync_all()
}

pub(super) fn provision(path: &Path, owner: u32) -> io::Result<()> {
    match OpenOptions::new()
        .read(true)
        .write(true)
        .create_new(true)
        .mode(0o644)
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC)
        .open(path)
    {
        Ok(file) => {
            file.set_len((2 * SLOT) as u64)?;
            write_record(&file, 0, 1, br#"{"journal":null,"writer":null}"#)?;
            write_record(&file, 1, 2, br#"{"journal":null,"writer":null}"#)?;
            File::open(path.parent().expect("work state parent"))?.sync_all()
        }
        Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {
            let file = OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC)
                .open(path)?;
            let metadata = file.metadata()?;
            if !metadata.is_file()
                || metadata.uid() != owner
                || metadata.mode() & 0o022 != 0
                || metadata.nlink() != 1
            {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "unprotected work state",
                ));
            }
            read_record(&file).map(drop)
        }
        Err(error) => Err(error),
    }
}

fn checked(path: &Path) -> io::Result<File> {
    for ancestor in path.parent().expect("state parent").ancestors() {
        let info = fs::symlink_metadata(ancestor)?;
        if !info.is_dir() || info.uid() != 0 || info.mode() & 0o022 != 0 {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "unprotected work state parent",
            ));
        }
    }
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC | libc::O_NONBLOCK)
        .open(path)?;
    let info = file.metadata()?;
    if !info.is_file() || info.uid() != 0 || info.mode() & 0o022 != 0 || info.nlink() != 1 {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "unprotected work state file",
        ));
    }
    Ok(file)
}

pub(super) fn initialize(uid: u32) -> io::Result<()> {
    // SAFETY: disabling process inspection prevents desktop peers from reopening the delegated FD.
    if unsafe { libc::prctl(libc::PR_SET_DUMPABLE, 0) } != 0 {
        return Err(io::Error::last_os_error());
    }
    let pid = std::process::id().to_string();
    if std::env::var("LISTEN_PID").ok().as_ref() != Some(&pid) {
        return Ok(());
    }
    let names = std::env::var("LISTEN_FDNAMES").unwrap_or_default();
    for (index, name) in names.split(':').enumerate().take(64) {
        if name != "work-state" {
            continue;
        }
        let raw = 3 + index as i32;
        // SAFETY: systemd's named descriptor is verified against the protected inode before use.
        let file = unsafe { File::from_raw_fd(raw) };
        let raw = file.as_raw_fd();
        let expected = checked(&path(uid))?.metadata()?;
        let actual = file.metadata()?;
        let flags = unsafe { libc::fcntl(raw, libc::F_GETFL) };
        if actual.dev() != expected.dev()
            || actual.ino() != expected.ino()
            || flags < 0
            || flags & libc::O_ACCMODE != libc::O_RDWR
        {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "invalid work writer descriptor",
            ));
        }
        if unsafe { libc::fcntl(raw, libc::F_SETFD, libc::FD_CLOEXEC) } < 0 {
            return Err(io::Error::last_os_error());
        }
        let previous = read_record(&file)?;
        let mut stored: Stored =
            serde_json::from_slice(&previous.data).map_err(io::Error::other)?;
        stored.writer = Some(identity()?);
        let data = serde_json::to_vec(&stored).map_err(io::Error::other)?;
        write_record(
            &file,
            1 - previous.index,
            previous
                .sequence
                .checked_add(1)
                .ok_or_else(|| io::Error::other("work sequence exhausted"))?,
            &data,
        )?;
        *WRITER.lock().unwrap_or_else(|e| e.into_inner()) = Some(file);
        return Ok(());
    }
    Ok(())
}

pub(super) fn writable() -> bool {
    WRITER.lock().unwrap_or_else(|e| e.into_inner()).is_some()
}

pub(super) fn load(uid: u32) -> Result<Option<Journal>, String> {
    let file = checked(&path(uid)).map_err(|e| e.to_string())?;
    let record = read_record(&file).map_err(|e| e.to_string())?;
    let stored: Stored =
        serde_json::from_slice(&record.data).map_err(|_| "invalid protected work journal")?;
    if let Some(ref journal) = stored.journal {
        journal.validate()?;
    }
    Ok(stored.journal)
}

pub(super) fn persist(journal: &Journal) -> Result<(), String> {
    let writer = WRITER.lock().unwrap_or_else(|e| e.into_inner());
    let file = writer
        .as_ref()
        .ok_or("strict work requires systemd 253+ and its protected writer descriptor")?;
    let previous = read_record(file).map_err(|e| e.to_string())?;
    let sequence = previous
        .sequence
        .checked_add(1)
        .ok_or("work storage generation exhausted")?;
    let data = serde_json::to_vec(&Stored {
        journal: Some(journal.clone()),
        writer: Some(identity().map_err(|e| e.to_string())?),
    })
    .map_err(|_| "invalid work journal")?;
    write_record(file, 1 - previous.index, sequence, &data).map_err(|e| e.to_string())
}

pub(super) fn require_disabled(uid: u32) -> Result<(), String> {
    if !path(uid).exists() {
        return Ok(());
    }
    if load(uid)?.is_some_and(|journal| !journal.off()) {
        return Err("disable strict work protection before uninstalling Helper".into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn protected_slots_recover_only_known_incomplete_writes_and_never_reset_on_upgrade() {
        let path = std::env::temp_dir().join(format!("work-slots-{}", std::process::id()));
        let _ = fs::remove_file(&path);
        provision(&path, unsafe { libc::getuid() }).unwrap();
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .open(&path)
            .unwrap();
        write_record(&file, 0, 3, b"public-active").unwrap();
        assert_eq!(read_record(&file).unwrap().data, b"public-active");
        provision(&path, unsafe { libc::getuid() }).unwrap();
        assert_eq!(read_record(&file).unwrap().data, b"public-active");
        file.write_all_at(&header(4, 1, b"next"), SLOT as u64)
            .unwrap();
        assert_eq!(read_record(&file).unwrap().data, b"public-active");
        file.write_all_at(&header(4, 2, b"next"), SLOT as u64)
            .unwrap();
        assert!(read_record(&file).is_err());
        drop(file);
        fs::remove_file(path).unwrap();
    }
}
